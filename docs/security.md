# Security

## On the workstation

- The agent runs as root from cron. It needs no account of its own; the code tree is root-owned.
- `dns_backup.conf` is sourced as shell code: the script warns if it or `.env` is group- or world-writable and refuses a conf that is not owned by the user running it. Keep both mode 600 (the installer does).
- Secrets live only in `.env`, which is parsed and never sourced. The dashboard key reaches `jabs_client.py` through its environment, never a command line, and goes only to `https://` (or loopback). Redirects are never followed.
- Images hold the whole card: they are written under `umask 077` and end up mode 600.
- `state/` (mode 700) holds the job id, the SSH key, pinned host keys and the lock.

## SSH to the nodes

- A dedicated ed25519 key (`state/id_ed25519`) is used only for these nodes.
- Host keys are pinned in `state/known_hosts` by `setup` after you compare the fingerprints; `StrictHostKeyChecking=yes` refuses a node whose key changed instead of trusting it silently. After reinstalling a node, run `setup` again.

## Sudo on the nodes

`setup` installs `/etc/sudoers.d/jabs-dns-backup` on each node, validated with `visudo -c`. It lists exact commands, not programs:

```text
Cmnd_Alias JABS_DNS_BACKUP = \
    /usr/bin/dd if\=/dev/mmcblk0 bs\=4M, \
    /usr/bin/dd if\=/dev/mmcblk0 bs\=4M status\=progress, \
    /usr/bin/systemctl stop keepalived, \
    /usr/bin/systemctl start keepalived, \
    ... one stop and one start per service
pi ALL=(root) NOPASSWD: JABS_DNS_BACKUP
```

`dd` can only read the card (never write it) and `systemctl` can only stop or start the listed services. Print it for your settings with `jabs-dns-backup sudoers`. The older rule (`dd` and `systemctl` with any arguments) is root-equivalent and should be removed from the nodes.

## Restore

`restore` refuses non-disk, mounted and root devices, verifies the checksum and sizes, and requires the device path to be typed.
