# JABS DNS Backup Agent

A bash script that images the SD card of each Raspberry Pi DNS node to a NAS, one node at a time with no DNS downtime, run by cron on a workstation. The shared JABS rules (API, secrets, `VERSION`, tests, README layout) are in [../dashboardv2/AGENTS.md](../dashboardv2/AGENTS.md); read its "JABS-wide conventions" section first.

## Rules

- `dns_backup.sh` reports to the dashboard through `jabs_client.py` and sends failure email through `emailer.py`, both stdlib-only Python. Wrap every call so a failure there can never abort or fail an imaging run.
- The dashboard URL and agent key live only in `.env` (read by `dotenv_get`, never sourced); a value in `dns_backup.conf` is ignored with a warning. The key reaches `jabs_client.py` through its environment, never as a command-line argument.
- API contract with the dashboard: `POST /api/v2/heartbeat`, `/api/v2/events`, `/api/v2/purge` and `/api/v2/jobs` (one job, targets `DNS1` and `DNS2`, the schedule from `JOB_CRON`). Every request carries `hostname`. See `../dashboardv2/docs/AGENTS_API_GUIDE.md`. Identity is by id: every event, purge and jobs entry carries the job's `job_id` (`JOB_ID` in `dns_backup.conf`, defaulting to `JOB_NAME`, so renaming `JOB_NAME` alone starts a new history; it is documented in the README and the conf example) and the node as `target_id` (`DNS1`/`DNS2`, never the host or IP); `job_name` and `target_label` are labels only. Scheduling is cron, outside the script: it only reports `JOB_CRON`, and the agent needs a grace period that covers the gap between runs (`agent set NAME --grace-minutes 10080` for weekly).
- Stop `keepalived` first and restart services in reverse order, and wait for a node to rejoin before touching its peer. The `EXIT` trap must restart services even when the script is interrupted; never weaken it.
- Only `dd` and `systemctl` get passwordless sudo on the nodes; do not ask for more.
- `--dry-run` writes no images. Dashboard events and the jobs report are still sent, with `[DRY RUN]` on the messages, so the setup can be tried.

## Layout and conventions

- Settings are in `dns_backup.conf` (gitignored; `dns_backup.conf.example` is the template) and SMTP credentials in `.env`.
- The version is the `MAJOR.MINOR.PATCH` in the root `VERSION` file, read by `dns_backup.sh` at start; never write it anywhere else.

## Testing

- stdlib `unittest`: `python3 -m unittest discover -s tests`. Add or update tests with every non-trivial change.
