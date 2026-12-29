# Configuration

Settings are in `dns_backup.conf` next to `dns_backup.sh` (sourced as shell code, so keep it root-owned, mode 600). Secrets are only in `.env`, which is parsed and never sourced. Both are created by the bootstrap from `dns_backup.conf.example` and `.env.example`.

## dns_backup.conf

| Variable | Default | Description |
| --- | --- | --- |
| `DNS1_HOST`, `DNS2_HOST` | `dns1`, `dns2` | The two nodes. Used when `NODES` is not set. |
| `NODES` | (unset) | Space-separated host list for any number of nodes (`NODES="dns1 dns2 dns3"`). Targets are `DNS1`, `DNS2`, ... by position, so keep the order. |
| `SSH_USER` | `pi` | Login user on the nodes. |
| `SSH_KEY` | `state/id_ed25519` | Private key used for the nodes only (created by `setup`). |
| `KNOWN_HOSTS_FILE` | `state/known_hosts` | Pinned host keys; unknown or changed keys are refused. |
| `SD_DEVICE` | `/dev/mmcblk0` | Block device imaged on each node. |
| `STOP_SERVICES` | `keepalived dns caddy` | Services stopped before imaging, in order (keepalived first). Restarted in reverse. |
| `DNS_CHECK_NAME` | (unset) | A name the other node must resolve before this one is stopped (needs `dig`). |
| `PEER_WAIT_SECONDS` | `120` | How long to wait for another node to be healthy before stopping one. If none is, the node is skipped. |
| `FAILOVER_WAIT` | `20` | Seconds to wait after stopping keepalived. |
| `REJOIN_WAIT` | `30` | Seconds to wait after restarting a node before the next. |
| `NAS_MOUNT` | `/mnt/nas-unas` | NAS mount point; must be a mount and writable. |
| `BACKUP_BASE_DIR` | `/mnt/nas-unas/backups` | Images go to `BACKUP_BASE_DIR/<node>/sd_image_<timestamp>.img.gz`. |
| `VERIFY_IMAGE` | `true` | Decompress each finished image and compare its size with the card; write a `.sha256` file beside it. A bad image is deleted and the node reported as failed. |
| `QUIESCE_NODE` | `true` | Flush the node's card and remount it read-only while it is copied, then read-write again, so the image holds clean filesystems (see [how-it-works.md](how-it-works.md)). Needs the helper `setup` installs on each node. `false` copies the live card (only crash-consistent). |
| `IMAGE_RETENTION_DAYS` | `90` | Delete images older than this (0 = keep forever). |
| `IMAGE_KEEP_MIN` | `2` | Never delete the newest N images of a node, even if they are old. |
| `IMAGE_KEEP_COUNT` | `0` | Keep at most this many images per node (0 = no limit). |
| `MIN_FREE_GB` | `10` | The run is refused when the NAS has less free space. |
| `JOB_NAME` | `DNS Backup` | Display name on the dashboard. |
| `JOB_ID` | generated | Leave unset; a UUID is kept in `state/job_id`. Never change it afterwards. |
| `JOB_CRON` | (unset) | The cron expression of your entry, shown as the job's schedule. Advisory. |
| `JABS_HOSTNAME` | hostname | Machine name reported to the dashboard. |
| `JABS_TIMEOUT` | `10` | Seconds per dashboard request. |
| `JABS_DD_PROGRESS_INTERVAL` | `30` | Seconds between progress reports while imaging. |

Hosts, devices and service names are validated on every run (and by `check`); unsafe values stop the run before anything is touched.

## Email alerts

An email is sent when a node fails, a node's services could not be restarted (check it at once), preflight fails, or the run is interrupted; optionally when a run succeeds.

```bash
EMAIL_SMTP_SERVER="smtp.example.com"
EMAIL_SMTP_PORT=587
EMAIL_USE_TLS=true
EMAIL_TO_ADDRS="admin@example.com,other@example.com"
EMAIL_NOTIFY_ON_ERROR=true
EMAIL_NOTIFY_ON_SUCCESS=false
```

Put `JABS_SMTP_USERNAME` and `JABS_SMTP_PASSWORD` in `.env`, then `sudo jabs-dns-backup test-email`. SMTP login without TLS is refused. During `--dry-run` alerts are sent with a `[DRY RUN]` prefix.

## .env

| Key | Description |
| --- | --- |
| `JABS_DASHBOARD_URL` | Dashboard base URL. Empty disables reporting. Plain `http://` only for loopback. |
| `JABS_AGENT_KEY` | The key printed once by `python -m app agent add`. |
| `JABS_ALLOW_INSECURE` | `1` allows plain `http://` on a trusted network. |
| `JABS_SMTP_USERNAME`, `JABS_SMTP_PASSWORD` | SMTP login. |
| `ENV_MODE` | `development` prefixes email subjects with `[DEV]`. |

The version is the `VERSION` file; it is not configurable.
