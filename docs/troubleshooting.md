# Logs and troubleshooting

Start with `sudo jabs-dns-backup check`: it tests everything a run needs without changing anything. Logs are `logs/sd_image_backup_<timestamp>.log` (`jabs-dns-backup logs [-f]`); cron output of a failed start goes to root's mail.

| Message or symptom | Meaning and fix |
| --- | --- |
| `Another run is already in progress` | `state/lock` is held by a running backup (or an update). Wait. |
| `Host key verification failed` | The node's key is not pinned or changed. Run `jabs-dns-backup setup` (after checking that the change is expected). |
| `sudo: a password is required` / sudo rule missing | Run `setup`, or `jabs-dns-backup sudoers` and install the file on the node. |
| `no other node was serving within ...s` | Another node must be serving before one is stopped. Fix the peer; the skipped node is retried at the next run. |
| `Could not stop ... on <host>` | The node was not imaged and its services were restarted. Check the sudo rule. |
| `Image check failed` | The archive did not decompress to the card's size; it was deleted. Check the NAS and the network and retry. |
| `... is not mounted` / `Only N GB free` | Mount the NAS, or raise free space or lower retention. `MIN_FREE_GB` sets the limit. |
| `Cannot save the job id` | `state/` is not writable; reporting is off for that run. |
| `refusing to send the API key over plain http` | Use `https://` or set `JABS_ALLOW_INSECURE=1`. |
| `HTTP 3xx (redirects are not followed)` | Point `JABS_DASHBOARD_URL` at the final URL. |
| `Refusing SMTP login without TLS` | Set `EMAIL_USE_TLS=true`. |
| Dashboard shows the agent down | The grace period must cover the run interval: `agent set DNS --grace-minutes 10080`. |
