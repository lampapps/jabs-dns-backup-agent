# JABS DNS Backup Agent

Creates a full compressed SD card image of each Raspberry Pi HA DNS node and writes it to a NAS, with no DNS downtime. It runs from a workstation as root, from cron, and drives the nodes over SSH: `keepalived` is stopped first so the virtual IP moves to the peer, the card is flushed and remounted read-only, streamed to the NAS and remounted read-write, the services are restarted, then the next node is done.

- Part of JABS; reports to the JABS dashboard (optional) and emails failures.
- Scheduling is cron; no admin console. The `jabs-dns-backup` command does setup, checks, restore and updates.
- Verifies every image (size, and that its filesystems are clean) and writes a `.sha256` file; will not stop a node unless a peer is serving.
- Bash plus stdlib-only Python; no pip install.

## Requirements

- A Linux workstation with `bash`, `git`, `ssh`, `gzip`, `flock`, `bc` and `python3`, and the NAS mounted
- Two or more Raspberry Pi nodes reachable over SSH
- Optional: a JABS dashboard 1.x to report to (the agent talks to its `/api/v2/` endpoints)

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/lampapps/jabs-dns-backup-agent/main/deploy/bootstrap.sh -o bootstrap.sh
sudo bash bootstrap.sh
sudo nano /opt/jabs-dns-backup/dns_backup.conf
sudo jabs-dns-backup setup
sudo jabs-dns-backup run --dry-run
sudo /opt/jabs-dns-backup/deploy/install.sh --schedule "0 1 * * 2"
```

Details, including why no service account is needed, are in [docs/install.md](docs/install.md).

## Documentation

| Topic | File |
| --- | --- |
| Install, scheduling, update | [docs/install.md](docs/install.md) |
| Settings and `.env` | [docs/configuration.md](docs/configuration.md) |
| Commands, retention | [docs/usage.md](docs/usage.md) |
| Restoring an image to an SD card | [docs/restore.md](docs/restore.md) |
| Design and file layout | [docs/how-it-works.md](docs/how-it-works.md) |
| Dashboard and email alerts | [docs/dashboard.md](docs/dashboard.md) |
| Keys, sudo rule, permissions | [docs/security.md](docs/security.md) |
| Messages and fixes | [docs/troubleshooting.md](docs/troubleshooting.md) |

## Email alerts

Failures, a node left without its services, a failed preflight and interrupted runs are emailed at once via `emailer.py`. See [docs/dashboard.md](docs/dashboard.md#email-alerts).

## Development

```bash
python3 -m unittest discover -s tests
```

See [AGENTS.md](AGENTS.md) for the project conventions.

## License

MIT, see [LICENSE.md](LICENSE.md).
