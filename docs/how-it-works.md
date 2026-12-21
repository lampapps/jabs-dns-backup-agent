# How it works

One run images each node in turn:

1. **Lock.** `flock` on `state/lock` keeps two runs (or an update) from overlapping; a second run exits at once.
2. **Preflight.** Settings, tools, pinned host keys, SSH, the nodes' sudo rights, the NAS mount and free space.
3. **Peer check.** Before a node is stopped, another node must be healthy: its `STOP_SERVICES` active and, with `DNS_CHECK_NAME`, answering. It waits up to `PEER_WAIT_SECONDS`; if no peer is healthy the node is skipped and reported, so DNS never goes dark.
4. **Stop** the services, keepalived first so the virtual IP moves to the peer.
5. **Image.** The card is streamed over SSH (`sudo dd | gzip`) into a temporary file on the NAS, created under `umask 077`.
6. **Restart** the services in reverse order and wait `REJOIN_WAIT`. An `EXIT` trap restarts them even if the script is interrupted.
7. **Verify and finalize.** The archive is decompressed and its size compared with the card; then it is renamed into place (mode 600) and a `.sha256` file is written beside it. Verification happens after the node is back in service.
8. **Retention** and a final report.

If stopping a service fails, the node is not imaged: what was stopped is restarted and the node is reported as failed.

## Files

```text
/opt/jabs-dns-backup/
├── dns_backup.sh        the imaging script
├── ctl.sh               the jabs-dns-backup command
├── jabs_client.py       dashboard client (stdlib)
├── emailer.py           alert emails (stdlib)
├── cron_next.py         next-run calculator for check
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
