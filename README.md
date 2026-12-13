# DNS Backup Agent

A Bash script that creates a full compressed SD card image of each Raspberry Pi 4 HA DNS node and writes it to a NAS — with **zero downtime**. Runs from a workstation and orchestrates both nodes over SSH.

Each Raspberry Pi4 runs keepalived, technitium, and caddy. All clients on the LAN point DNS to one Virtual IP. If DNS1 goes down, the Virtual IP is moved to the DNS2. This script automates the process of shutting down DNS1, saving an image of it to a NAS, restarting DNS1, then shutting down DNS2 and saving an image of that. 

## Requirements

- A workstation with `bash`, `ssh` and `python3`, with the NAS mounted
- Optional: a JABS dashboard (`jabs_dashboard`) to report to; works with dashboard 1.x (the script talks to its `/api/v2/` endpoints, identifies the job by id and sends a `run_id` on every event)
- Two Raspberry Pi nodes reachable over SSH

**1. SSH key authentication** (required — the script uses `BatchMode=yes` and will not prompt for passwords):

```bash
# On your workstation
ssh-keygen -t ed25519 -C "dns_backup"               # if you don't have a key yet
ssh-copy-id pi@dns1
ssh-copy-id pi@dns2
```

**2. Passwordless sudo for `dd` and `systemctl`** on each node:

```bash
# Run on dns1 (and repeat on dns2)
echo 'pi ALL=(ALL) NOPASSWD: /usr/bin/dd, /usr/bin/systemctl' \
  | sudo tee /etc/sudoers.d/sd_image_backup
sudo chmod 440 /etc/sudoers.d/sd_image_backup
```

> Only `dd` and `systemctl` are granted passwordless sudo, nothing broader.

## Install

Runs in place from this repo directory — `dns_backup.sh` only sources a
config file next to itself (`dns_backup.conf`), so no `/usr/local/sbin` or
`/etc` install step is needed:

```bash
cp dns_backup.conf.example dns_backup.conf
chmod 600 dns_backup.conf
cp .env.example .env
chmod 600 .env

nano dns_backup.conf   # set DNS1_HOST, DNS2_HOST, SSH_USER
```

Secrets go in `.env`, never in the conf: the dashboard URL and key, and the SMTP login.

### Scheduling

```bash
sudo tee /etc/cron.d/dns_backup <<'EOF'
0 1 * * 2 root /path/to/dns_backup_agent/dns_backup.sh
EOF
```

That runs it every Tuesday at 01:00. Cron does the scheduling; the script only reports the `JOB_CRON` you give it to the dashboard.

## Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `DNS1_HOST` | `dns1` | Hostname or IP of the first node |
| `DNS2_HOST` | `dns2` | Hostname or IP of the second node |
| `SSH_USER` | `pi` | SSH login user on each node |
| `SD_DEVICE` | `/dev/mmcblk0` | SD card block device (built-in slot on RPi4) |
| `STOP_SERVICES` | `keepalived dns caddy` | Services to stop (space-separated, stop order) |
| `FAILOVER_WAIT` | `20` | Seconds to wait after stopping keepalived before imaging |
| `REJOIN_WAIT` | `30` | Seconds to wait after restarting a node before imaging the peer |
| `NAS_MOUNT` | `/mnt/nas-unas` | NAS mount point on the workstation |
| `BACKUP_BASE_DIR` | `/mnt/nas-unas/backups` | Root directory for image output |
| `IMAGE_RETENTION_DAYS` | `90` | Days to keep old `.img.gz` files (0 = keep forever) |
| `JABS_DASHBOARD_URL` | (unset) | In `.env` (a value in the conf is ignored): JABS dashboard base URL, e.g. `https://jabs-server:5002`. Set to enable reporting; leave unset/empty to disable. A plain `http://` URL is refused unless the host is loopback or `JABS_ALLOW_INSECURE=1`. |
| `JABS_ALLOW_INSECURE` | (unset) | In `.env`: set to `1` to allow a plain `http://` dashboard URL on a trusted network. |
| `JABS_AGENT_KEY` | (unset) | In `.env`: API key for this agent, shown once when you register it on the dashboard. |
| `JABS_TIMEOUT` | `10` | Per-request timeout (seconds) for calls to the JABS dashboard. |
| `JABS_HOSTNAME` | this machine's hostname | Machine name reported to the dashboard, shown beside the job. |
| `JOB_NAME` | `DNS Backup` | The job's display name on the dashboard; both nodes are targets of it. |
| `JOB_ID` | a UUID generated on the first run and kept in `state/job_id` | The job's identity on the dashboard (its history is kept under it). Leave it unset; `JOB_NAME` can be renamed freely. Set it only to override the generated id (for example to keep an existing job's history), and never change it afterwards. |
| `JOB_CRON` | (unset) | The cron expression of your crontab entry, shown as the job's schedule. Advisory: the script cannot see the crontab. |
| `EMAIL_SMTP_SERVER` | (unset) | SMTP server for failure alert emails. Email is disabled unless this and `EMAIL_TO_ADDRS` are set. See [Email alerts](#email-alerts). |
| `EMAIL_SMTP_PORT` | `587` | SMTP port. |
| `EMAIL_USE_TLS` | `true` | Use STARTTLS. |
| `EMAIL_TO_ADDRS` | (unset) | Comma-separated recipient list. |
| `EMAIL_NOTIFY_ON_ERROR` | `true` | Email on failures. |
| `EMAIL_NOTIFY_ON_SUCCESS` | `false` | Also email when a run completes cleanly. |

The version reported to the dashboard is not a config option — it's the
`VERSION` file next to `dns_backup.sh`, bumped in git each
time the script changes.

## Usage

### Dry run

```bash
./dns_backup.sh --dry-run
```

### Restoring to a new SD card

Insert the replacement SD card into your workstation. Find its device with `lsblk`, then:

```bash
gunzip -c /mnt/nas-unas/backups/dns1/sd_image_20260501_030000.img.gz \
  | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync
```

Replace `/dev/sdX` with the actual device of the new card. The restored card is an exact clone — insert it into the RPi and it boots normally. The card must be at least as large as the original.

## How it works

For each node in turn:

1. Stop services — `keepalived` is stopped first, immediately handing the virtual IP to the peer node. DNS clients see zero downtime.
2. Wait briefly for the peer to claim the VIP.
3. Stream the SD card over SSH (`dd | gzip`) directly into a `.img.gz` file on the NAS.
4. Restart services in reverse order; wait for the node to fully rejoin before touching the peer.

An `EXIT` trap ensures services are restarted even if the script is interrupted. If stopping a service fails, the node is not imaged: whatever was already stopped is restarted and the node is reported as failed. Each image is written under `umask 077` to a temporary file and then renamed, so it is never group- or world-readable. Old images are removed per node, and only the ones actually deleted are reported to the dashboard as purged.

### File layout

```text
/mnt/nas-unas/backups/
├── dns1/
│   └── sd_image_20260501_030000.img.gz
└── dns2/
    └── sd_image_20260501_030512.img.gz

dns_backup_agent/
└── logs/
    └── sd_image_backup_20260501_030000.log   ← orchestration log (covers both nodes)
```

Logs are kept locally next to the script (not on the NAS) and are pruned by
`cleanup_old_images()` on the same `IMAGE_RETENTION_DAYS` schedule as the
image files they document.

## Dashboard integration (optional)

`dns_backup.sh` can report each node's imaging run to a JABS dashboard as a
monitored job, via `jabs_client.py` (a small stdlib-only Python HTTP client
— no `pip install` needed, requires `python3`).

Register this agent on the dashboard, on the dashboard host (dashboard 1.x; it prints the key once):

```bash
.venv/bin/python -m app agent add DNS --host <this workstation>
.venv/bin/python -m app agent set DNS --grace-minutes 10080
```

The second command matters. The dashboard marks an agent down, and emails an offline alert, when it hears nothing for its grace period (60 minutes by default). This script only talks to the dashboard while it runs, so with one run a week the grace period must cover the gap: 10080 minutes (7 days) is the longest the dashboard allows. A weekly run fits, and if a run is missed the agent goes down about a week after its last contact. Around the autumn clock change the gap is an hour longer, which can briefly show a false down.

Then put the URL and the key in `.env` (they are secrets, and a value left in `dns_backup.conf` is ignored with a warning):

```bash
JABS_DASHBOARD_URL="https://<server>:5002"
JABS_AGENT_KEY="..."
```

`jabs_client.py` refuses a plain `http://` URL unless the host is loopback or `JABS_ALLOW_INSECURE=1` is set in `.env`, and it never follows redirects, so the key cannot be forwarded to another address; either problem is logged and never stops the imaging run. The key is handed to `jabs_client.py` in its environment, never on a command line. Every request is authenticated by that key alone (sent as the `X-API-Key` header) and carries this machine's name (`JABS_HOSTNAME`). A rejected key or an unreachable dashboard is logged once per run as a `WARN`.

**How nodes map to JABS jobs:** the whole run is one job (`JOB_NAME`, default
`DNS Backup`, identified on the dashboard by `JOB_ID`, the UUID in `state/job_id`) and each node is one of
its targets, `DNS1` and `DNS2`. Each node keeps the same `target_id` on every
run, rather than a new dated ID per run, so the dashboard shows one target per
node instead of a new one on every image. Each run starts by reporting the job
to the dashboard (`/api/v2/jobs`):
its schedule (`JOB_CRON`, shown as enabled when set), and for each node the
source (`<host>:<SD_DEVICE>`) and the destination (`<BACKUP_BASE_DIR>/<host>/`).
The Agents page lists these in the agent's Configuration section.
Each node's run sends:

- a start event when imaging begins,
- a generic "still imaging" heartbeat every `JABS_PROGRESS_INTERVAL` seconds
  (default 300), plus richer best-effort progress every
  `JABS_DD_PROGRESS_INTERVAL` seconds (default 30) parsed from
  `dd status=progress` (bytes copied so far and transfer rate — no
  percent/ETA, since the total SD card size isn't known up front),
- a completion event (`backup_complete` or `error`) when it finishes, with
  duration and the resulting image file's size,
- or, if the script is interrupted (signal/crash) mid-image, a
  `backup_complete` event with `status=stopped` from the `EXIT` trap — the
  job is finalized (not left "running") but distinct from success/failure.

A bare heartbeat (`/api/v2/heartbeat`: host online + agent version, no job) is also sent at
the very start of each run and between and after the nodes.

**Retention:** this agent has no API to tell the dashboard when to purge its
job records. The dashboard deletes runs older than its own `retention.runs_days`
setting; `IMAGE_RETENTION_DAYS` here only controls pruning of this script's own
local `.img.gz` files, independent of the dashboard's copy of the data. Each
image the script deletes is reported to the dashboard so its run shows as
`purged`.

Reporting is fire-and-forget and best-effort: during `--dry-run` it is still
sent, with `[DRY RUN]` on the messages, and any failure (server unreachable,
bad response, `python3` missing) is logged as a `WARN` but never fails the
imaging run itself. Leave `JABS_DASHBOARD_URL` out of `.env` to disable it
completely.

## Email alerts

Independent of the JABS dashboard (which only sends digests), `dns_backup.sh`
emails you immediately when a run goes wrong, via `emailer.py` (stdlib only,
requires `python3`). An email is sent when:

- a node's imaging fails (including not being able to create the output
  directory),
- a node's services could not be restarted after imaging — that node may be
  left without DNS, so check it right away,
- the run aborts in preflight (SSH unreachable, NAS not mounted/writable,
  missing dependency, ...),
- the script is terminated mid-run (the `EXIT` trap restarts the node's
  services first, and the email says whether that worked),
- optionally, when both nodes complete cleanly (`EMAIL_NOTIFY_ON_SUCCESS=true`).

`emailer.py` refuses to log in to SMTP when `EMAIL_USE_TLS` is off: the alert is not sent and the reason is logged.

Settings in `dns_backup.conf` (email stays off until both server and
recipients are set):

```bash
EMAIL_SMTP_SERVER="smtp.example.com"
EMAIL_SMTP_PORT=587
EMAIL_USE_TLS=true
EMAIL_TO_ADDRS="admin@example.com,other@example.com"   # comma-separated
EMAIL_NOTIFY_ON_ERROR=true
EMAIL_NOTIFY_ON_SUCCESS=false
```

SMTP credentials go in `.env` (not the conf file), which `emailer.py` reads
itself so the password never appears on a command line:

```bash
cp .env.example .env && chmod 600 .env
# then set JABS_SMTP_USERNAME and JABS_SMTP_PASSWORD
./dns_backup.sh --test-email      # send a test message and exit
```

During `--dry-run`, failure emails are still sent with a `[DRY RUN]` subject
prefix so the setup can be exercised. A send failure is logged as a warning
and never fails or aborts the imaging run.

## Logs and troubleshooting

- Each run writes `logs/sd_image_backup_<timestamp>.log` next to the script (stdout shows the same lines).
- `Cannot save the job id` means `state/` is not writable: dashboard reporting is off for that run. Fix the permissions, or set `JOB_ID` in `dns_backup.conf`.
- `refusing to send the API key over plain http` means `JABS_DASHBOARD_URL` is `http://` to a non-loopback host: use `https://`, or set `JABS_ALLOW_INSECURE=1` in `.env`.
- `HTTP 3xx (redirects are not followed)`: point `JABS_DASHBOARD_URL` at the final URL.
- `Could not stop ... on <host>`: the node was not imaged and its services were restarted; check `sudo systemctl stop` works over SSH.
- `Refusing SMTP login without TLS`: set `EMAIL_USE_TLS=true`.

## Security

- The agent runs as the dedicated `jabs` account. `dns_backup.conf` is sourced as shell code, so the script warns when it or `.env` is group- or world-writable (and `.env` when group- or world-readable), and refuses to source a conf that is not owned by the current user or is group- or world-writable. Keep both at mode 600.
- Secrets (dashboard key, SMTP login) live only in `.env`, which is parsed and never sourced. The key reaches `jabs_client.py` through its environment, never a command line.
- The API key goes only to an `https://` dashboard (or loopback), and redirects are never followed.
- Images contain the whole SD card; they are created under `umask 077` and end up mode 600.
- `state/job_id` (mode 600) holds only the job's identifier, not a secret.
- The nodes need passwordless sudo for `dd` and `systemctl` only.

## Development

```bash
python3 -m unittest discover -s tests
```

See [AGENTS.md](AGENTS.md) for the project conventions.

## License

MIT, see [LICENSE.md](LICENSE.md).
