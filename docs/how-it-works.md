# How it works

One run images each node in turn:

1. **Lock.** `flock` on `state/lock` keeps two runs (or an update) from overlapping; a second run exits at once.
2. **Preflight.** Settings, tools, pinned host keys, SSH, the nodes' sudo rights, the NAS mount and free space.
3. **Peer check.** Before a node is stopped, another node must be healthy: its `STOP_SERVICES` active and, with `DNS_CHECK_NAME`, answering. It waits up to `PEER_WAIT_SECONDS`; if no peer is healthy the node is skipped and reported, so DNS never goes dark.
4. **Stop** the services, keepalived first so the virtual IP moves to the peer.
5. **Flush and go read-only** (`QUIESCE_NODE`). The node's helper `/usr/local/sbin/jabs-dns-quiesce ro` syncs and remounts the card's filesystems read-only, so the journal is flushed and nothing changes while it is read. A plain remount is tried first; when files are still open for writing the kernel's emergency remount (SysRq `u`) does it. A node that cannot go read-only is not imaged.
6. **Image.** The card is streamed over SSH (`sudo dd | gzip`) into a temporary file on the NAS, created under `umask 077`.
7. **Read-write again, then restart** the services in reverse order and wait `REJOIN_WAIT`. An `EXIT` trap does both even if the script is interrupted, and the helper's own timer remounts the card read-write after 3 hours if the backup machine never returns.
8. **Verify and finalize.** The archive is decompressed and its size compared with the card, and the ext4 superblocks inside are read: a filesystem that still "needs recovery" was copied while mounted read-write and the image is refused. Then it is renamed into place (mode 600) and a `.sha256` file is written beside it. Verification happens after the node is back in service.
9. **Retention** and a final report.

If stopping a service fails, or the card cannot be made read-only, the node is not imaged: what was stopped is restarted and the node is reported as failed.

## Why read-only

Copying a card whose filesystem is mounted read-write gives an image that is only crash-consistent: blocks written after the copy passed them, or still waiting in the journal, are missing or stale. A restored card then replays the journal at boot and may hold a stale file (for example a half-written Caddy certificate record). With the card read-only the copy is exact, the superblock is clean, and `check` of the image can prove it. The node's SSH login and `dd` keep working read-only; the services are stopped meanwhile, so nothing important is writing.

## Files

```text
/opt/jabs-dns-backup/
├── dns_backup.sh        the imaging script
├── ctl.sh               the jabs-dns-backup command
├── jabs_client.py       dashboard client (stdlib)
├── emailer.py           alert emails (stdlib)
├── cron_next.py         next-run calculator for check
├── image_check.py       reads the ext4 state out of a finished image
├── node/                jabs-dns-quiesce, the helper installed on each node
├── deploy/              bootstrap, install, update, command template
├── dns_backup.conf      settings (untracked)
├── .env                 secrets (untracked)
├── state/               job_id, known_hosts, SSH key, lock, seen_tags (mode 700)
└── logs/                one log per run

/mnt/nas-unas/backups/<node>/sd_image_<timestamp>.img.gz  (+ .sha256)
/usr/local/bin/jabs-dns-backup
/etc/cron.d/jabs-dns-backup
```

The wrapper in `/usr/local/bin` is rendered from `deploy/command.sh` and runs `ctl.sh` as root. Cron calls it, so a cron run and a manual run behave identically.
