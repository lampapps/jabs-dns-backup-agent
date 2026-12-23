# Dashboard integration (optional)

The agent works without a dashboard; a reporting failure is logged as a `WARN` and never changes the result. It works with jabs-dashboard 1.x and talks only to its `/api/v2/` endpoints (see the dashboard's `docs/AGENTS_API_GUIDE.md`).

## Register

On the dashboard host (the key is printed once):

```bash
jabs-dashboard
```
Tab 1 - Agents -> Add

or by CLI

```bash
.venv/bin/python -m app agent add DNS --host <this workstation>
.venv/bin/python -m app agent set DNS --grace-minutes 10080
```

The second command matters: the agent only talks to the dashboard while it runs, so the default 60-minute grace period would show it as down between runs. 10080 minutes (7 days) is the longest allowed and fits a weekly run. Around the autumn clock change the gap is an hour longer, which can briefly show a false down.

Then in `.env`:

```bash
JABS_DASHBOARD_URL="https://<server>:5000"
JABS_AGENT_KEY="..."
```

## What is reported

- One job (`JOB_NAME`, identity `JOB_ID` in `state/job_id`) per run, with each node as a target (`DNS1`, `DNS2`, ...). A target keeps the same id on every run.
- The job's schedule (`JOB_CRON`), and per node the source (`<host>:<SD_DEVICE>`) and destination.
- Per node: a start event, progress (bytes and rate) every `JABS_DD_PROGRESS_INTERVAL` seconds, and a completion or error event with duration and image size. An interrupted run sends `status=stopped`.
- A bare heartbeat at the start and between the nodes.
- Every deleted image as purged. Dashboard run history follows its own `retention.runs_days`.


