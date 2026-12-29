# Install

## Requirements

- A Linux workstation that stays on for the run, with the NAS mounted. Debian or Ubuntu are supported by the bootstrap script; elsewhere install the prerequisites yourself.
- `bash`, `git`, `ssh`, `ssh-keyscan`, `gzip`, `sha256sum`, `flock` (util-linux), `bc` and `python3`. Optional: `dig` (`dnsutils`) for the node health check.
- Two (or more) Raspberry Pi DNS nodes reachable over SSH, running keepalived plus your DNS service.
- Optional: a JABS dashboard 1.x.

## Quick start

As root:

```bash
curl -fsSL https://raw.githubusercontent.com/lampapps/jabs-dns-backup-agent/main/deploy/bootstrap.sh -o bootstrap.sh
sudo bash bootstrap.sh
```

It installs missing prerequisites (asks first, or use `--yes`), clones the newest release tag into `/opt/jabs-dns-backup`, creates `dns_backup.conf` and `.env` from their examples (mode 600) and installs the command `/usr/local/bin/jabs-dns-backup`. It is safe to run again.

Options: `--dir DIR`, `--ref TAG`, `--schedule "0 1 * * 2"`, `--yes`, `--no-deps`, `--dry-run`.

## Next steps

```bash
sudo nano /opt/jabs-dns-backup/dns_backup.conf     # nodes, SSH_USER, NAS_MOUNT, BACKUP_BASE_DIR
sudo jabs-dns-backup setup                         # SSH key, pinned host keys, sudo rule on the nodes
sudo jabs-dns-backup run --dry-run                 # nothing is written
sudo /opt/jabs-dns-backup/deploy/install.sh --schedule "0 1 * * 2"
```

`setup` creates a dedicated SSH key in `state/`, shows each node's host key fingerprints and pins them after you confirm, copies the key to the node (asks for the node user's password once), installs the sudo rule with `visudo -c` and the read-only helper `/usr/local/sbin/jabs-dns-quiesce` and finishes with `check`.

Set `JOB_CRON` in `dns_backup.conf` to the same expression, so the dashboard shows the schedule.

## Why root and no service account

Unlike the dashboard, this agent needs no account of its own. It runs from cron on a workstation, reads nothing local and only needs the SSH key, the NAS mount and its own directory. Running it as root keeps the NAS image files owned by one identity and matches the other JABS agents. The privileges that matter are on the nodes, where the SSH user gets a rule limited to exact commands (see [security.md](security.md)).

## Scheduling

Cron runs `jabs-dns-backup run` as root through `/etc/cron.d/jabs-dns-backup`. `install.sh --schedule` writes it; `--no-schedule` removes it; running `install.sh` without options leaves it alone. The scheduling stays on cron, there is no timer unit.

## Update and uninstall

```bash
sudo jabs-dns-backup update --check     # installed and newest release
sudo jabs-dns-backup update             # move to the newest release tag
sudo /opt/jabs-dns-backup/deploy/install.sh --uninstall
```

`update` only moves between release tags and only when you run it. It refuses local changes, a branch (without `--force`), a run in progress, and a tag whose commit changed since it was first seen (`state/seen_tags`). If the new version fails its checks, the previous one is put back. Settings, `.env`, `state/`, logs and images are never touched. `--uninstall` removes the command and the cron entry only.
