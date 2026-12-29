# Usage

Every command is `jabs-dns-backup COMMAND`; it re-runs itself as root through sudo.

| Command | What it does |
| --- | --- |
| `setup` | SSH key, pinned host keys and the sudo rule on each node, then `check`. Safe to repeat. |
| `check` | Read-only report: settings, NAS mount and free space, SSH, sudo rights, dashboard, email and the cron entry with its next run. Exit code 1 on a problem. |
| `run [--dry-run]` | Image the nodes now. Cron runs this. `--dry-run` writes nothing but still reports. |
| `sudoers` | Print the sudoers file the nodes need (for `SSH_USER`, `SD_DEVICE` and `STOP_SERVICES`). |
| `test-email` | Send a test alert. |
| `restore IMAGE DEVICE` | Write an image to an SD card in this machine. |
| `logs [-f]` | Show or follow the newest run log. |
| `update [--check]` | Move to the newest release tag. |
| `reset` | Remove `state/` (job id, host keys, SSH key). |
| `version`, `help` | `help` prints copy-paste commands with this host's real paths. |

## Scheduling

```bash
sudo /opt/jabs-dns-backup/deploy/install.sh --schedule "0 1 * * 2"   # Tuesdays 01:00
sudo /opt/jabs-dns-backup/deploy/install.sh --no-schedule
```

Set `JOB_CRON` in `dns_backup.conf` to the same expression.

## Restoring to a new SD card

Insert the card into the workstation, find it with `lsblk`, unmount it, then:

```bash
sudo jabs-dns-backup restore /mnt/nas-unas/backups/pi4-1-dns/sd_image_20260501_030000.img.gz /dev/sdX
```

`restore` refuses anything that is not a whole disk, a device that is mounted or holds the running system, a card smaller than the image, and an image whose `.sha256` does not match. You must type the device path to continue (`--yes` skips this). The restored card is an exact clone; put it in the node and it boots. Step-by-step instructions, card sizes and fixes are in [restore.md](restore.md).

## Retention

After each run, images older than `IMAGE_RETENTION_DAYS` are deleted, except the newest `IMAGE_KEEP_MIN` per node; `IMAGE_KEEP_COUNT` caps the count. A `.sha256` file goes with its image. Each deleted image is reported to the dashboard as purged. Run logs follow the same age limit.
