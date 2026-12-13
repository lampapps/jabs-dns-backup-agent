#!/usr/bin/env python3
"""
jabs_client.py — Minimal HTTP client for the JABS Agent API.

Implements the endpoints described in docs/AGENTS_API_GUIDE.md of the
JABS jabs_dashboard repo (not part of this standalone dns_backup_agent repo):
    POST /api/v2/heartbeat
    POST /api/v2/events
    POST /api/v2/purge
    POST /api/v2/jobs
(dashboard 1.x). A job is identified by --job-id and a target by
--target-id; --job-name and --target-label are display text only.

This exists so dns_backup.sh (a bash script) can report activity to a
JABS dashboard without hand-rolling JSON in bash. It's intentionally
dependency free (stdlib only: argparse + urllib) so it runs on any box with
python3 and nothing else installed.

Design goals, matching the guide's "treat as fire-and-forget" note:
  - Every call is best-effort. Network failures, timeouts, and non-2xx
    responses are reported on stderr but NEVER raise or exit non-zero,
    so a flaky/absent JABS server never breaks the calling backup job.
  - Short default timeout (10s) so a hung server doesn't stall the caller.

Auth: every request must include the agent's API key, sent as the
X-API-Key header. Pass it in the JABS_AGENT_KEY environment variable (a
command-line --agent-key is visible to every user in `ps`, so avoid it).
Register the agent on the dashboard (python -m app agent add NAME) to
obtain a key.

Usage:
    jabs_client.py heartbeat --server-url URL [--version V] [--agent-type T] \
        [--hostname H]

    jabs_client.py event --server-url URL --agent-key KEY \
        --job-id ID --target-id ID --run-id R \
        [--version V] [--agent-type T] [--event-type E] \
        [--message M] [--stage S] [--job-run-id ID] \
        [--target-label N] [--job-name J] [--backup-type T] \
        [--source S] [--destination D] [--status success|failed|stopped] \
        [--duration-seconds F] [--files-backed-up N] \
        [--bytes-backed-up N] [--bytes-compressed N] \
        [--bytes-per-second F] [--current-item PATH] \
        [--error-code N] [--error-message M] [--external-id X] \
        [--hostname H] [--timeout SEC]

An event without --job-id, --target-id and --run-id is not sent (the API
requires all three); use `heartbeat` for a bare "I am alive".

    jabs_client.py purge --server-url URL --agent-key KEY \
        --job-id ID --target-id ID --external-id ID1 [--external-id ID2 ...] \
        [--message M]

Call `purge` right after deleting specific rotated-out artifact(s) whose
external_id was previously reported on an `event` call's backup_complete,
to mark the matching run(s) as purged on the dashboard.

    jabs_client.py jobs --server-url URL [--hostname H] --job-id ID \
        --job-name J [--job-type T] [--cron EXPR] --target ID LABEL SOURCE DESTINATION \
        [--target ...]

Reports what the job copies (and when cron runs it) for the dashboard's
Agents page. Each call replaces the previous report, so send every target.
A set --cron counts as an enabled schedule: this client cannot see the
crontab.

See AGENTS_API_GUIDE.md for full field semantics and server behavior.
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_TIMEOUT = 10.0
LOOPBACK_HOSTS = ("localhost", "127.0.0.1", "::1")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow a redirect, so the X-API-Key header cannot be forwarded to another URL."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def insecure_url_error(url):
    """An error message when url is plain http to a non-loopback host (and JABS_ALLOW_INSECURE is not 1), else None."""
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme == "https":
        return None
    if parsed.scheme != "http":
        return f"refusing {url!r}: the dashboard URL must start with https://"
    if (parsed.hostname or "").lower() in LOOPBACK_HOSTS or os.environ.get("JABS_ALLOW_INSECURE") == "1":
        return None
    return (f"refusing to send the API key over plain http to {parsed.hostname}: use an https:// dashboard URL "
            "(or set JABS_ALLOW_INSECURE=1 in .env to allow http on a trusted network)")


def _post(url, payload, timeout, agent_key):
    """POST JSON, return (status_code_or_None, body_text)."""
    problem = insecure_url_error(url)
    if problem:
        return None, problem
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=data,
        method="POST",
        headers={"Content-Type": "application/json", "X-API-Key": agent_key or ""},
    )
    try:
        with _OPENER.open(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        body = ""
        try:
            body = e.read().decode("utf-8", "replace")
        except Exception:
            pass
        return e.code, body
    except Exception as e:
        return None, str(e)


def _report(status, body):
    if status is None:
        print(f"jabs_client: request failed: {body}", file=sys.stderr)
    elif status >= 300:
        redirect = " (redirects are not followed)" if status < 400 else ""
        print(f"jabs_client: HTTP {status}{redirect}: {body}", file=sys.stderr)
    elif body:
        print(f"jabs_client: OK ({status}): {body}")


def cmd_heartbeat(args):
    payload = {}
    for key, val in ("version", args.version), ("agent_type", args.agent_type), ("hostname", args.hostname):
        if val:
            payload[key] = val
    url = args.server_url.rstrip("/") + "/api/v2/heartbeat"
    status, body = _post(url, payload, args.timeout, args.agent_key)
    _report(status, body)


def cmd_event(args):
    if not (args.job_id and args.target_id and args.run_id):
        print("jabs_client: an event needs --job-id, --target-id and --run-id; not sent", file=sys.stderr)
        return
    payload = {}

    optional_str = {
        "version": args.version,
        "agent_type": args.agent_type,
        "event_type": args.event_type,
        "message": args.message,
        "stage": args.stage,
        "run_id": args.run_id,
        "job_run_id": args.job_run_id,
        "job_id": args.job_id,
        "target_id": args.target_id,
        "target_label": args.target_label,
        "job_name": args.job_name,
        "backup_type": args.backup_type,
        "source": args.source,
        "destination": args.destination,
        "status": args.status,
        "current_item": args.current_item,
        "error_message": args.error_message,
    }
    for key, val in optional_str.items():
        if val is not None and val != "":
            payload[key] = val

    if args.duration_seconds is not None:
        payload["duration_seconds"] = args.duration_seconds
    if args.files_backed_up is not None:
        payload["files_backed_up"] = args.files_backed_up
    if args.bytes_backed_up is not None:
        payload["bytes_backed_up"] = args.bytes_backed_up
    if args.bytes_compressed is not None:
        payload["bytes_compressed"] = args.bytes_compressed
    if args.bytes_per_second is not None:
        payload["bytes_per_second"] = args.bytes_per_second
    if args.error_code is not None:
        payload["error_code"] = args.error_code
    if args.external_id is not None and args.external_id != "":
        payload["external_id"] = args.external_id
    if args.hostname:
        payload["hostname"] = args.hostname

    url = args.server_url.rstrip("/") + "/api/v2/events"
    status, body = _post(url, payload, args.timeout, args.agent_key)
    _report(status, body)


def build_jobs_payload(args):
    """The /api/v2/jobs body for `jobs`: one job, one target per --target, the schedule from --cron."""
    job = {
        "job_id": args.job_id,
        "job_name": args.job_name,
        "schedules": [{"cron": cron, "enabled": True} for cron in (args.cron or []) if cron],
        "targets": [{"target_id": target_id, "target_label": label, "source": source, "destination": destination}
                    for target_id, label, source, destination in (args.target or [])],
    }
    payload = {"jobs": [job]}
    if args.job_type:
        job["job_type"] = args.job_type
    if args.hostname:
        payload["hostname"] = args.hostname
    return payload


def cmd_jobs(args):
    url = args.server_url.rstrip("/") + "/api/v2/jobs"
    status, body = _post(url, build_jobs_payload(args), args.timeout, args.agent_key)
    if status == 404:
        # An older dashboard: not an error worth a warning on every run.
        print("jabs_client: this dashboard has no /api/v2/jobs (needs dashboard 1.0.0 or newer)")
        return
    _report(status, body)


def cmd_purge(args):
    external_ids = [x for x in (args.external_id or []) if x]
    if not external_ids:
        print("jabs_client: purge requires at least one --external-id", file=sys.stderr)
        return

    payload = {
        "job_id": args.job_id,
        "target_id": args.target_id,
        "external_ids": external_ids,
    }
    if args.message:
        payload["message"] = args.message

    url = args.server_url.rstrip("/") + "/api/v2/purge"
    status, body = _post(url, payload, args.timeout, args.agent_key)
    _report(status, body)


def build_parser():
    parser = argparse.ArgumentParser(description="JABS agent monitoring API client")
    sub = parser.add_subparsers(dest="command", required=True)

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--server-url", required=True, help="e.g. https://jabs-server:5002 (plain http only for loopback or JABS_ALLOW_INSECURE=1)")
    common.add_argument("--agent-key", default=os.environ.get("JABS_AGENT_KEY"),
                         help="API key for this agent (default: JABS_AGENT_KEY env var)")
    common.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT)

    hb = sub.add_parser("heartbeat", parents=[common], help="POST /api/v2/heartbeat")
    hb.add_argument("--version")
    hb.add_argument("--agent-type")
    hb.add_argument("--hostname", help="The machine this agent runs on")
    hb.set_defaults(func=cmd_heartbeat)

    ev = sub.add_parser("event", parents=[common], help="POST /api/v2/events")
    ev.add_argument("--version")
    ev.add_argument("--agent-type")
    ev.add_argument("--event-type", choices=["heartbeat", "backup_complete", "error"])
    ev.add_argument("--message")
    ev.add_argument("--stage")
    ev.add_argument("--run-id", help="One id per imaging run of a target (required)")
    ev.add_argument("--job-run-id", help="Shared ID for every target/pair in one overall script invocation")
    ev.add_argument("--job-id", help="The job's stable id (required)")
    ev.add_argument("--target-id", help="The target's stable id within the job (required)")
    ev.add_argument("--target-label")
    ev.add_argument("--job-name")
    ev.add_argument("--backup-type")
    ev.add_argument("--source")
    ev.add_argument("--destination")
    ev.add_argument("--status", choices=["success", "failed", "stopped"])
    ev.add_argument("--duration-seconds", type=float)
    ev.add_argument("--files-backed-up", type=int)
    ev.add_argument("--bytes-backed-up", type=int)
    ev.add_argument("--bytes-compressed", type=int)
    ev.add_argument("--bytes-per-second", type=float)
    ev.add_argument("--current-item")
    ev.add_argument("--error-code", type=int)
    ev.add_argument("--error-message")
    ev.add_argument("--external-id", help="Opaque ID of the artifact this run produced (e.g. image filename)")
    ev.add_argument("--hostname", help="The machine this agent runs on")
    ev.set_defaults(func=cmd_event)

    jb = sub.add_parser("jobs", parents=[common], help="POST /api/v2/jobs")
    jb.add_argument("--job-id", required=True)
    jb.add_argument("--job-name", required=True)
    jb.add_argument("--hostname", help="The machine this agent runs on")
    jb.add_argument("--job-type", help="What kind of job it is, shown as a badge (e.g. DNS)")
    jb.add_argument("--cron", action="append", help="A cron expression the job runs on; repeat for several")
    jb.add_argument("--target", nargs=4, action="append", metavar=("ID", "LABEL", "SOURCE", "DESTINATION"),
                    help="One thing the job copies; repeat for several")
    jb.set_defaults(func=cmd_jobs)

    pg = sub.add_parser("purge", parents=[common], help="POST /api/v2/purge")
    pg.add_argument("--job-id", required=True)
    pg.add_argument("--target-id", required=True)
    pg.add_argument("--external-id", action="append",
                     help="external_id of a deleted artifact; repeat for multiple")
    pg.add_argument("--message")
    pg.set_defaults(func=cmd_purge)

    return parser


def main():
    parser = build_parser()
    args = parser.parse_args()
    if not args.agent_key:
        print("jabs_client: warning: no API key provided (--agent-key or JABS_AGENT_KEY)", file=sys.stderr)
    try:
        args.func(args)
    except Exception as e:
        # This client is best-effort by design — never propagate a hard
        # failure back to the caller (see module docstring).
        print(f"jabs_client: unexpected error: {e}", file=sys.stderr)
    sys.exit(0)


if __name__ == "__main__":
    main()
