# Security

This agent runs as root on a workstation and logs in to each Raspberry Pi node (the machines that get imaged) over SSH. Three things make that safe: a dedicated SSH key, pinned host keys, and a sudo rule on the nodes that allows only the exact commands the backup needs.

## Set up SSH access to the nodes

`sudo jabs-dns-backup setup` does all of this for you and is safe to repeat. Run it after you have set `NODE_HOSTS` and `SSH_USER` in `dns_backup.conf`. The steps below describe what it does, and how to do each one by hand.

### Before you start

- Each node accepts SSH logins on port 22 for `SSH_USER` (default `pi`) with a password, so the key can be copied once. If password login is off, add the key by hand (see "By hand").
- `SSH_USER` can run `sudo` on the node (it is asked for its password once, to install the sudo rule).
- The workstation can reach every node by the name or address in `NODE_HOSTS`.

### 1. Create the key (workstation)

`setup` creates an ed25519 key without a passphrase (cron cannot type one) in `state/id_ed25519`, mode 600, used only for these nodes. If the file exists it is kept, never replaced. To use another path, set `SSH_KEY`.

### 2. Pin each node's host key

`setup` fetches the node's host keys and shows their fingerprints. Compare one with the node itself, then answer yes:

```bash
# on the node
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

The key is stored in `state/known_hosts`. Backups use `StrictHostKeyChecking=yes`, so they never trust a node on first use and refuse one whose key changed.

### 3. Copy the key to each node

`setup` runs `ssh-copy-id` for you and asks for `SSH_USER`'s password on the node once. Afterwards the key logs in without a password and the password is no longer used. To do it by hand, from the workstation:

```bash
sudo ssh-copy-id -i /opt/jabs-dns-backup/state/id_ed25519.pub \
    -o UserKnownHostsFile=/opt/jabs-dns-backup/state/known_hosts pi@NODE
```

Without `ssh-copy-id`, print the public key and append it to `~/.ssh/authorized_keys` of `SSH_USER` on the node (the directory mode 700, the file mode 600):

```bash
sudo cat /opt/jabs-dns-backup/state/id_ed25519.pub
```

### 4. Install the sudo rule and the read-only helper on each node

`setup` offers to install `/etc/sudoers.d/jabs-dns-backup` and `/usr/local/sbin/jabs-dns-quiesce` on each node and validates the rule with `visudo -c` first (it asks for the node user's sudo password). It does the same again when `check` finds the helper missing or different from this version's, for example after an update. To do it by hand:

```bash
sudo jabs-dns-backup sudoers > jabs-dns-backup.sudoers
scp jabs-dns-backup.sudoers pi@NODE:/tmp/
scp /opt/jabs-dns-backup/node/jabs-dns-quiesce pi@NODE:/tmp/
ssh -t pi@NODE 'sudo sh -c "visudo -cf /tmp/jabs-dns-backup.sudoers && install -m 440 -o root -g root /tmp/jabs-dns-backup.sudoers /etc/sudoers.d/jabs-dns-backup && install -m 755 -o root -g root /tmp/jabs-dns-quiesce /usr/local/sbin/jabs-dns-quiesce"; rm -f /tmp/jabs-dns-backup.sudoers /tmp/jabs-dns-quiesce'
```

The helper is only needed with `QUIESCE_NODE=true` (the default).

### 5. Verify

```bash
sudo jabs-dns-backup check
```

It reports, per node, the pinned host key, key login and the sudo rights. Fix anything it flags, then run `sudo jabs-dns-backup run --dry-run`.

### Later changes

| Situation | What to do |
| --- | --- |
| Node reinstalled or its SSH host key changed | Check the change is expected, then run `sudo jabs-dns-backup setup` again (remove the old line with `sudo ssh-keygen -R NODE -f /opt/jabs-dns-backup/state/known_hosts` first). |
| New node | Add it to `NODE_HOSTS`, run `setup`. |
| `SD_DEVICE`, `STOP_SERVICES`, `SSH_USER` or `QUIESCE_NODE` changed, or after an `update` | Run `setup`: the sudo rule and the read-only helper are checked and reinstalled when they differ. |
| Key lost or suspected leaked | Remove the key line from `~/.ssh/authorized_keys` on every node, run `sudo jabs-dns-backup reset` (this also forgets the dashboard job id and pinned host keys), then `setup`. |
| Retiring the agent | Delete `/etc/sudoers.d/jabs-dns-backup`, `/usr/local/sbin/jabs-dns-quiesce` and the key line in `authorized_keys` on each node. |

## On the workstation

- The agent runs as root from cron. It needs no account of its own; the code tree is root-owned.
- `dns_backup.conf` is sourced as shell code: the script warns if it or `.env` is group- or world-writable and refuses a conf that is not owned by the user running it. Keep both mode 600 (the installer does).
- Secrets live only in `.env`, which is parsed and never sourced. The dashboard key reaches `jabs_client.py` through its environment, never a command line, and goes only to `https://` (or loopback). Redirects are never followed.
- Images hold the whole card, including any secrets on it: they are written under `umask 077` and end up mode 600. Protect the NAS share accordingly.
- `state/` (mode 700) holds the job id, the SSH key, pinned host keys and the lock. Anyone who can read the private key can log in to the nodes as `SSH_USER`, so do not copy `state/` elsewhere.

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
    /usr/local/sbin/jabs-dns-quiesce ro, \
    /usr/local/sbin/jabs-dns-quiesce rw
pi ALL=(root) NOPASSWD: JABS_DNS_BACKUP
```

`dd` can only read the card (never write it) and `systemctl` can only stop or start the listed services. `jabs-dns-quiesce` is a short root-owned shell script (`node/jabs-dns-quiesce`) that takes only `ro` or `rw`: it syncs and remounts the node's block-device filesystems read-only (or back), and arms a timer that undoes it after 3 hours if the backup machine never does. It ignores the environment and runs nothing else. Print it for your settings with `jabs-dns-backup sudoers`. The older rule (`dd` and `systemctl` with any arguments) is root-equivalent and should be removed from the nodes.

## Restore

`restore` refuses non-disk, mounted and root devices, verifies the checksum and sizes, and requires the device path to be typed. See [restore.md](restore.md).
