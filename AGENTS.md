# JABS DNS Backup Agent

A bash script that images the SD card of each Raspberry Pi DNS node to a NAS, one node at a time with no DNS downtime, run by cron on a workstation as root. The few JABS-wide rules it needs are copied under "JABS-wide rules" below, so this file stands alone.

## Rules

- `dns_backup.sh` reports to the dashboard through `jabs_client.py` and sends failure email through `emailer.py`, both stdlib-only Python. Wrap every call so a failure there can never abort or fail an imaging run.
- The dashboard URL and agent key live only in `.env` (read by `dotenv_get`, never sourced); a value in `dns_backup.conf` is ignored with a warning. The key reaches `jabs_client.py` through its environment, never as a command-line argument.
- API contract with the dashboard: `POST /api/v2/heartbeat`, `/api/v2/events`, `/api/v2/purge` and `/api/v2/jobs` (one job, targets `DNS1` and `DNS2`, the schedule from `JOB_CRON`). Every request carries `hostname`. The contract is the dashboard's [AGENTS_API_GUIDE.md](../jabs_dashboard/docs/AGENTS_API_GUIDE.md), also at <https://github.com/lampapps/jabs_dashboard/blob/main/docs/AGENTS_API_GUIDE.md>. Every event carries `run_id` (required from dashboard 1.0.0). Identity is by id: every event, purge and jobs entry carries the job's `job_id` (a UUID generated once and kept in `state/job_id`, mode 600, gitignored; `JOB_ID` in `dns_backup.conf` may override it; never derived from `JOB_NAME`) and the node as `target_id` (`DNS1`/`DNS2`, never the host or IP); `job_name` and `target_label` are labels only. Scheduling is cron, outside the script: it only reports `JOB_CRON`, and the agent needs a grace period that covers the gap between runs (`agent set NAME --grace-minutes 10080` for weekly).
- Stop `keepalived` first and restart services in reverse order, and wait for a node to rejoin before touching its peer. The `EXIT` trap must restart services even when the script is interrupted; never weaken it.
- If stopping a service fails the node is not imaged: restart what was stopped and report the node as failed. The image is written under `umask 077`. Only images whose `rm` succeeded are reported to `/api/v2/purge`. Never pack a host and a node id into one colon-delimited string (IPv6 literals).
- `jabs_client.py` refuses an `http://` dashboard URL unless the host is loopback or `JABS_ALLOW_INSECURE=1`, and never follows redirects (the `X-API-Key` must not be forwarded). `emailer.py` refuses to log in to SMTP when TLS is off. At startup the script warns about a loose `.env` or conf and refuses to source a conf that is not owned by the current user or is group/world-writable.
- The nodes get a sudoers rule of exact commands only (`print_sudoers`: `dd if=SD_DEVICE bs=4M [status=progress]`, `systemctl stop|start SERVICE` and, with `QUIESCE_NODE`, `/usr/local/sbin/jabs-dns-quiesce ro|rw`); never widen it. That helper (`node/jabs-dns-quiesce`, POSIX sh, installed by `setup`, compared by checksum in `check`) syncs and remounts the card read-only for the copy and back; `image_node` must always undo it (`resume_node`, also in the EXIT trap) and an image whose ext4 journal "needs recovery" is refused (`image_check.py`). SSH uses a dedicated key and pinned host keys (`StrictHostKeyChecking=yes`, `state/known_hosts`). A run takes the `flock` on `state/lock`, and a node is only stopped when a peer is serving.
- Images are verified and get a `.sha256`; retention never deletes the newest `IMAGE_KEEP_MIN`. Hosts, devices and service names are validated (`validate_config`) before use.
- `--dry-run` writes no images. Dashboard events and the jobs report are still sent, with `[DRY RUN]` on the messages, so the setup can be tried.

## Layout and conventions

- Settings are in `dns_backup.conf` (gitignored; `dns_backup.conf.example` is the template) and SMTP credentials in `.env`.
- `ctl.sh` is the `jabs-dns-backup` command (setup, check, restore, logs, update, reset) and sources `dns_backup.sh` (which only runs `main` when executed). `deploy/` holds `bootstrap.sh`, `install.sh` (command wrapper and `/etc/cron.d/jabs-dns-backup`), `update.sh` (release tags only, moved tags refused) and `command.sh`; keep them idempotent. Docs are in `docs/`, one file per topic.
- Keep top-level functions in `dns_backup.sh` ending in `^}`: tests extract them by regex.
- The version is the `MAJOR.MINOR.PATCH` in the root `VERSION` file, read by `dns_backup.sh` at start; never write it anywhere else.

## Testing

- stdlib `unittest`: `python3 -m unittest discover -s tests` (includes script, installer and update tests; shellcheck runs when installed). Add or update tests with every non-trivial change.

## JABS-wide rules

- Purpose: a home-lab LAN where unattended agents report to the JABS dashboard, which shows them and emails a digest and offline alerts. The dashboard is optional for an agent: a dashboard or email failure is logged and never changes a job's result.
- Secrets only in this component's own `.env`, never hardcoded or committed. Non-secret settings live in `dns_backup.conf` with the checked-in `dns_backup.conf.example` beside it.
- `VERSION` at the repo root holds `MAJOR.MINOR.PATCH` and nothing else declares it. Every commit bumps it (PATCH for fixes, docs and tests; MINOR for a backward-compatible feature; MAJOR for a breaking change) and its message starts with the new number: `0.1.2 - <message>`.
- Compatibility: the dashboard's MAJOR number is the API version; this agent works with dashboard 1.x.
- Agents run as root from cron or systemd (this one has no account of its own); do not design around a dedicated user.
- Bash agents use `set -uo pipefail`, report through `jabs_client.py`, send email through `emailer.py`, and wrap those calls so a failure cannot abort the job.
- Tests are stdlib `unittest`; add or update them with every non-trivial change.
- README.md headings, in this order (omit one that does not apply, do not rename): Requirements, Install, Configuration, Usage, How it works, Dashboard integration (optional), Email alerts, Logs and troubleshooting, Security, Development, License. This README is short: Configuration, Usage and the rest live in `docs/*.md` behind a Documentation table. Fenced blocks have a language, tables use `| --- |` separators, and the README passes markdownlint with `MD013` off and `MD024` siblings only.
