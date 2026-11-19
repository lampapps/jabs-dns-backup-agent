"""Dashboard reporting: jabs_client.py against a stub server, and dns_backup.sh's own helpers run in bash."""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "dns_backup.sh")
CLIENT = os.path.join(ROOT, "jabs_client.py")
KEY = "k3y-not-for-ps"


def _function(name: str) -> str:
    """A top-level function of dns_backup.sh, as text."""
    text = open(SCRIPT, encoding="utf-8").read()
    match = (re.search(rf"^{re.escape(name)}\(\) \{{[^\n]*\}}$", text, re.M)
             or re.search(rf"^{re.escape(name)}\(\) \{{\n.*?^\}}$", text, re.S | re.M))
    assert match, f"{name} not found in dns_backup.sh"
    return match.group(0)


class StubDashboard:
    """Records every request and answers with a fixed status."""

    def __init__(self, status=201):
        self.requests = []
        stub = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                stub.requests.append({"path": self.path, "key": self.headers.get("X-API-Key"), "json": json.loads(body)})
                self.send_response(status)
                self.end_headers()
                self.wfile.write(b'{"success": true}')

            def log_message(self, *args):
                pass

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def run_client(url, *args, key=KEY):
    env = {**os.environ, "JABS_AGENT_KEY": key}
    return subprocess.run([sys.executable, CLIENT, *args, "--server-url", url], capture_output=True, text=True,
                          env=env, check=False)


class ClientTests(unittest.TestCase):
    def setUp(self):
        self.stub = StubDashboard()
        self.addCleanup(self.stub.close)

    def test_jobs_report_has_the_ids_schedule_targets_and_hostname(self):
        run = run_client(self.stub.url, "jobs", "--hostname", "workstation", "--job-id", "dns-backup",
                         "--job-name", "DNS Backup", "--cron", "0 1 * * 2",
                         "--target", "DNS1", "DNS1", "10.0.0.2:/dev/mmcblk0", "/nas/backups/10.0.0.2/",
                         "--target", "DNS2", "DNS2", "10.0.0.3:/dev/mmcblk0", "/nas/backups/10.0.0.3/")
        self.assertEqual(run.returncode, 0)
        (request,) = self.stub.requests
        self.assertEqual((request["path"], request["key"]), ("/api/v2/jobs", KEY))
        self.assertEqual(request["json"], {"hostname": "workstation", "jobs": [{
            "job_id": "dns-backup", "job_name": "DNS Backup",
            "schedules": [{"cron": "0 1 * * 2", "enabled": True}],
            "targets": [
                {"target_id": "DNS1", "target_label": "DNS1", "source": "10.0.0.2:/dev/mmcblk0",
                 "destination": "/nas/backups/10.0.0.2/"},
                {"target_id": "DNS2", "target_label": "DNS2", "source": "10.0.0.3:/dev/mmcblk0",
                 "destination": "/nas/backups/10.0.0.3/"}]}]})

    def test_without_a_cron_the_job_has_no_schedules(self):
        run_client(self.stub.url, "jobs", "--job-id", "J", "--job-name", "J", "--target", "N", "N", "s", "d")
        job = self.stub.requests[0]["json"]["jobs"][0]
        self.assertEqual(job["schedules"], [])
        self.assertNotIn("hostname", self.stub.requests[0]["json"])

    def test_the_heartbeat_has_the_version_type_and_host_only(self):
        run_client(self.stub.url, "heartbeat", "--version", "0.5.0", "--agent-type", "DNS Backup",
                   "--hostname", "workstation")
        run_client(self.stub.url, "heartbeat")
        first, second = self.stub.requests
        self.assertEqual(first["path"], "/api/v2/heartbeat")
        self.assertEqual(first["json"], {"version": "0.5.0", "agent_type": "DNS Backup", "hostname": "workstation"})
        self.assertEqual(second["json"], {})

    def test_events_go_to_the_v2_endpoint_with_both_ids(self):
        run_client(self.stub.url, "event", "--job-id", "dns-backup", "--target-id", "DNS1", "--job-name", "DNS Backup",
                   "--target-label", "DNS1", "--event-type", "heartbeat", "--message", "hi", "--run-id", "r1")
        (request,) = self.stub.requests
        self.assertEqual(request["path"], "/api/v2/events")
        self.assertEqual(request["json"], {"job_id": "dns-backup", "target_id": "DNS1", "job_name": "DNS Backup",
                                           "target_label": "DNS1", "event_type": "heartbeat", "message": "hi",
                                           "run_id": "r1"})

    def test_an_event_without_both_ids_is_not_sent(self):
        run = run_client(self.stub.url, "event", "--message", "a")
        run_client(self.stub.url, "event", "--job-id", "J", "--message", "b")
        run_client(self.stub.url, "event", "--target-id", "T", "--message", "c")
        self.assertEqual(run.returncode, 0)
        self.assertIn("needs --job-id and --target-id", run.stderr)
        self.assertEqual(self.stub.requests, [])

    def test_purge_names_the_job_and_target(self):
        run_client(self.stub.url, "purge", "--job-id", "dns-backup", "--target-id", "DNS1", "--external-id", "a.img.gz",
                   "--external-id", "b.img.gz", "--message", "old")
        (request,) = self.stub.requests
        self.assertEqual(request["path"], "/api/v2/purge")
        self.assertEqual(request["json"], {"job_id": "dns-backup", "target_id": "DNS1",
                                           "external_ids": ["a.img.gz", "b.img.gz"], "message": "old"})

    def test_events_carry_the_hostname_only_when_given(self):
        ids = ("--job-id", "J", "--target-id", "T")
        run_client(self.stub.url, "event", *ids, "--message", "a", "--hostname", "workstation")
        run_client(self.stub.url, "event", *ids, "--message", "b")
        self.assertEqual(self.stub.requests[0]["json"]["hostname"], "workstation")
        self.assertNotIn("hostname", self.stub.requests[1]["json"])

    def test_an_old_dashboard_without_the_endpoint_is_a_note_not_an_error(self):
        stub = StubDashboard(status=404)
        self.addCleanup(stub.close)
        run = run_client(stub.url, "jobs", "--job-id", "J", "--job-name", "J", "--target", "N", "N", "s", "d")
        self.assertEqual(run.returncode, 0)
        self.assertIn("0.5.0", run.stdout)
        self.assertNotIn("jabs_client: HTTP", run.stderr)

    def test_a_rejected_key_is_reported_on_stderr_and_still_exits_zero(self):
        stub = StubDashboard(status=403)
        self.addCleanup(stub.close)
        run = run_client(stub.url, "event", "--job-id", "J", "--target-id", "T", "--message", "x")
        self.assertEqual(run.returncode, 0)
        self.assertIn("jabs_client: HTTP 403", run.stderr)

    def test_an_unreachable_dashboard_never_fails_the_caller(self):
        run = run_client("http://127.0.0.1:9", "jobs", "--job-id", "J", "--job-name", "J", "--timeout", "1")
        self.assertEqual(run.returncode, 0)
        self.assertIn("request failed", run.stderr)


@unittest.skipUnless(shutil.which("bash"), "bash not available")
class DotenvTests(unittest.TestCase):
    def get(self, content, key="JABS_AGENT_KEY"):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, ".env")
            if content is not None:
                with open(path, "w", encoding="utf-8") as handle:
                    handle.write(content)
            script = f'set -uo pipefail; ENV_FILE="$1"; {_function("dotenv_get")}\ndotenv_get "$2"'
            result = subprocess.run(["bash", "-c", script, "x", path, key], capture_output=True, text=True, check=True)
        return result.stdout

    def test_plain_quoted_and_exported_values(self):
        self.assertEqual(self.get("JABS_AGENT_KEY=abc\n"), "abc")
        self.assertEqual(self.get('JABS_AGENT_KEY="abc"\n'), "abc")
        self.assertEqual(self.get("JABS_AGENT_KEY='abc'\n"), "abc")
        self.assertEqual(self.get("export JABS_AGENT_KEY=abc\n"), "abc")
        self.assertEqual(self.get("  JABS_AGENT_KEY =  abc  \n"), "abc")

    def test_comments_blank_lines_and_other_keys_are_skipped_and_the_last_value_wins(self):
        text = "# JABS_AGENT_KEY=old\n\nOTHER=1\nJABS_AGENT_KEY=first\nJABS_AGENT_KEY=second\n"
        self.assertEqual(self.get(text), "second")
        self.assertEqual(self.get("OTHER=1\n"), "")

    def test_values_keep_equals_signs_and_hashes_and_a_last_line_without_a_newline(self):
        self.assertEqual(self.get("JABS_DASHBOARD_URL=http://h:5002/x?a=b#c", "JABS_DASHBOARD_URL"),
                         "http://h:5002/x?a=b#c")

    def test_a_missing_file_reads_as_empty_and_the_file_is_never_executed(self):
        self.assertEqual(self.get(None), "")
        with tempfile.TemporaryDirectory() as tmp:
            marker = os.path.join(tmp, "ran")
            self.assertEqual(self.get(f"JABS_AGENT_KEY=$(touch {marker})\n"), f"$(touch {marker})")
            self.assertFalse(os.path.exists(marker))


@unittest.skipUnless(shutil.which("bash"), "bash not available")
class WrapperTests(unittest.TestCase):
    """jabs_event/jabs_heartbeat/jabs_jobs/jabs_purge run in bash with a fake python3 that records how it was called."""

    FAKE = '#!/bin/bash\n{ printf "ARGS"; printf " <%s>" "$@"; printf "\\nKEY=%s\\n" "${JABS_AGENT_KEY:-}"; } >> "$CAPTURE"\n'

    def run_calls(self, calls, fake_output=""):
        with tempfile.TemporaryDirectory() as tmp:
            fake = os.path.join(tmp, "python3")
            with open(fake, "w", encoding="utf-8") as handle:
                handle.write(self.FAKE + (f'echo "{fake_output}"\n' if fake_output else ""))
            os.chmod(fake, 0o755)
            capture, log = os.path.join(tmp, "capture"), os.path.join(tmp, "log")
            functions = "\n".join(_function(n) for n in ("jabs_enabled", "_jabs_call", "jabs_event", "jabs_heartbeat",
                                                          "jabs_jobs", "jabs_purge"))
            script = f"""set -uo pipefail
DRY_RUN=false; JABS_DASHBOARD_URL=http://dash:5002; JABS_AGENT_KEY={KEY}; JABS_AGENT_VERSION=1.2.3
JABS_TIMEOUT=5; JABS_HOSTNAME=workstation; JABS_CLIENT=/x/jabs_client.py; JOB_NAME="DNS Backup"; JOB_ID="dns-backup"
DNS1_HOST=d1; DNS2_HOST=d2; SD_DEVICE=/dev/mmcblk0; BACKUP_BASE_DIR=/nas/b; JOB_CRON="0 1 * * 2"
_JABS_WARNED=false
log_warn() {{ echo "WARN: $*" >> "$LOG"; }}
{functions}
{calls}
"""
            env = {**os.environ, "PATH": tmp + os.pathsep + os.environ["PATH"], "CAPTURE": capture, "LOG": log}
            subprocess.run(["bash", "-c", script], env=env, check=True, capture_output=True, text=True)
            read = lambda p: open(p, encoding="utf-8").read() if os.path.exists(p) else ""  # noqa: E731
            return read(capture), read(log)

    def test_the_key_is_in_the_environment_and_never_in_the_arguments(self):
        captured, _ = self.run_calls('jabs_event --message hi --target-id T\njabs_heartbeat\njabs_jobs\n'
                                     'jabs_purge --target-id T --external-id x')
        calls = [line for line in captured.splitlines() if line.startswith("ARGS")]
        self.assertEqual(len(calls), 4)
        self.assertFalse(any(KEY in line for line in calls))
        self.assertEqual(captured.count(f"KEY={KEY}"), 4)

    def test_events_heartbeats_and_jobs_carry_the_hostname_but_purge_does_not(self):
        captured, _ = self.run_calls('jabs_event --message hi --target-id T\njabs_heartbeat\njabs_jobs\n'
                                     'jabs_purge --target-id T --external-id x')
        event, heartbeat, jobs, purge = [line for line in captured.splitlines() if line.startswith("ARGS")]
        self.assertIn("<event>", event)
        self.assertIn("<--hostname> <workstation>", event)
        self.assertIn("<--agent-type> <DNS Backup>", event)
        self.assertIn("<heartbeat>", heartbeat)
        self.assertIn("<--hostname> <workstation>", heartbeat)
        self.assertIn("<--version> <1.2.3>", heartbeat)
        self.assertNotIn("--job-id", heartbeat)
        self.assertIn("<jobs>", jobs)
        self.assertIn("<--hostname> <workstation>", jobs)
        self.assertIn("<purge>", purge)
        self.assertNotIn("--hostname", purge)

    def test_events_and_purges_carry_the_job_id(self):
        captured, _ = self.run_calls('jabs_event --message hi --target-id T\njabs_purge --target-id T --external-id x')
        event, purge = [line for line in captured.splitlines() if line.startswith("ARGS")]
        self.assertIn("<--job-id> <dns-backup>", event)
        self.assertIn("<--job-id> <dns-backup>", purge)

    def test_the_job_id_defaults_to_the_job_name_and_can_be_set_apart(self):
        job_id = subprocess.run(
            ["bash", "-c", 'JOB_NAME="Weekly DNS"; : "${JOB_ID:=${JOB_NAME}}"; echo "$JOB_ID"'],
            capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(job_id, "Weekly DNS")
        kept = subprocess.run(
            ["bash", "-c", 'JOB_NAME="Renamed"; JOB_ID="DNS Backup"; : "${JOB_ID:=${JOB_NAME}}"; echo "$JOB_ID"'],
            capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(kept, "DNS Backup")
        text = open(SCRIPT, encoding="utf-8").read()
        self.assertIn(': "${JOB_ID:=${JOB_NAME}}"', text)

    def test_the_jobs_call_lists_both_nodes_by_id_and_the_cron(self):
        captured, _ = self.run_calls("jabs_jobs")
        line = next(line for line in captured.splitlines() if line.startswith("ARGS"))
        self.assertIn("<--job-id> <dns-backup> <--job-name> <DNS Backup>", line)
        self.assertIn("<--target> <DNS1> <DNS1> <d1:/dev/mmcblk0> </nas/b/d1/>", line)
        self.assertIn("<--target> <DNS2> <DNS2> <d2:/dev/mmcblk0> </nas/b/d2/>", line)
        self.assertIn("<--cron> <0 1 * * 2>", line)

    def test_without_a_cron_none_is_sent(self):
        captured, _ = self.run_calls('JOB_CRON=""\njabs_jobs')
        self.assertNotIn("--cron", captured)

    def test_a_dry_run_tags_the_message(self):
        captured, _ = self.run_calls("DRY_RUN=true\njabs_event --message hi --target-id T")
        self.assertIn("<--message> <[DRY RUN] hi>", captured)

    def test_nothing_is_sent_without_a_dashboard_url(self):
        captured, _ = self.run_calls('JABS_DASHBOARD_URL=""\njabs_event --message hi\njabs_heartbeat\njabs_jobs\njabs_purge --target-id T')
        self.assertEqual(captured, "")

    def test_a_rejected_request_is_logged_once_per_run(self):
        _, log = self.run_calls("jabs_event --message a --target-id T\njabs_event --message b --target-id T\njabs_jobs",
                                fake_output="jabs_client: HTTP 403: bad key")
        self.assertEqual(log.count("WARN: JABS"), 1)
        self.assertIn("HTTP 403", log)

    def test_a_good_response_logs_nothing(self):
        _, log = self.run_calls("jabs_event --message a --target-id T", fake_output="jabs_client: OK (201): {}")
        self.assertEqual(log, "")


@unittest.skipUnless(shutil.which("bash"), "bash not available")
class ConfWarningTests(unittest.TestCase):
    def run_script(self, conf):
        with tempfile.TemporaryDirectory() as tmp:
            for name in ("dns_backup.sh", "VERSION"):
                shutil.copy(os.path.join(ROOT, name), tmp)
            with open(os.path.join(tmp, "dns_backup.conf"), "w", encoding="utf-8") as handle:
                handle.write(conf)
            bindir = os.path.join(tmp, "bin")
            os.mkdir(bindir)
            with open(os.path.join(bindir, "ssh"), "w", encoding="utf-8") as handle:
                handle.write("#!/bin/bash\nexit 1\n")
            os.chmod(os.path.join(bindir, "ssh"), 0o755)
            env = {**os.environ, "PATH": bindir + os.pathsep + os.environ["PATH"]}
            return subprocess.run(["bash", os.path.join(tmp, "dns_backup.sh"), "--dry-run"], env=env,
                                  capture_output=True, text=True, check=False, timeout=60)

    def test_a_key_left_in_the_conf_is_ignored_with_a_warning(self):
        run = self.run_script('DNS1_HOST=d1\nDNS2_HOST=d2\nJABS_DASHBOARD_URL="http://h:5001"\nJABS_AGENT_KEY="abc"\n')
        self.assertIn("they are ignored. Move them to", run.stdout)
        self.assertNotIn("abc", run.stdout + run.stderr)

    def test_a_conf_without_them_has_no_warning(self):
        run = self.run_script("DNS1_HOST=d1\nDNS2_HOST=d2\n")
        self.assertNotIn("they are ignored", run.stdout)


if __name__ == "__main__":
    unittest.main()
