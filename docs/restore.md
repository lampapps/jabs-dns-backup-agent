# Restoring an image to an SD card

Each image is a complete copy of a node's SD card (`/dev/mmcblk0` by default), compressed with gzip. Restoring writes it back to a card, which then boots as that node: same hostname, IP address, SSH host keys, DNS data and keepalived settings.

Run the restore on the machine that has the NAS mounted and `jabs-dns-backup` installed (the one that makes the backups), with the new card in a card reader on that machine.

## Before you start

- **Find out which node you are replacing.** Images live in one folder per node, named after the node's host as in `NODES` (for example `pi4-1-dns`, not `dns1`).
- **Use a card at least as large as the image holds.** Two cards sold as "32 GB" can differ by a few hundred MB; `restore` refuses a card that is smaller than the image. DNS1 and DNS2 may need different sizes (see [Card size](#card-size)).
- **Power off the node you are replacing**, or at least keep the restored card out of the network until the old node is off. A restored card is an exact clone: two machines with the same IP address and keepalived identity disturb each other and the DNS service.
- **Know what will be erased.** Everything on the target device is overwritten.

## Steps

### 1. Choose the image

```bash
ls -lh /mnt/nas-unas/backups/pi4-1-dns/
```

```text
-rw-rw---- 1 977 sambashare 2.8G Dec 22 01:15 sd_image_20261222_010002.img.gz
-rw-rw---- 1 977 sambashare 2.8G Dec 29 10:30 sd_image_20261229_101508.img.gz
-rw-rw---- 1 977 sambashare   98 Dec 29 10:33 sd_image_20261229_101508.img.gz.sha256
```

The name holds the time the run started (`YYYYMMDD_HHMMSS`). Normally take the newest image that has a `.sha256` file beside it. The checksum is written only after the image passed its size check, so an image without one was made by a version before 0.8.0 (no checks) or was copied without it. Images from before 0.8.2 that lack a `.sha256` may hold progress text in the data; check them first (see [Checking an image](#checking-an-image)).

### 2. Find the card

Insert the card, then list the disks:

```bash
lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINTS
```

```text
NAME          SIZE MODEL                        TRAN   MOUNTPOINTS
sda          29.7G STORAGE DEVICE               usb
└─sda1       29.7G                                     /media/jim/6233-3464
nvme1n1     476.9G SAMSUNG MZVL2512HDJD-00BL7   nvme
├─nvme1n1p1   300M                              nvme   /boot/efi
└─nvme1n1p2 476.6G                              nvme   /
```

The card is the removable `usb` disk: `sda` here. Use the whole disk (`/dev/sda`), never a partition (`/dev/sda1`). Check the size and model against what you inserted. A wrong device is the one mistake this procedure cannot undo; `restore` refuses the disk holding `/`, but not another data disk.

To see the exact size in bytes:

```bash
sudo blockdev --getsize64 /dev/sda
```

### 3. Unmount the card

Desktop systems mount cards automatically (here at `/media/jim/6233-3464`). `restore` refuses a device that is mounted, so unmount every partition first:

```bash
sudo umount /dev/sda1
```

If the card has several partitions, unmount them all: `sudo umount /dev/sda?*`. A "not mounted" message is harmless.

### 4. Dry run (recommended)

```bash
sudo jabs-dns-backup restore --dry-run /mnt/nas-unas/backups/pi4-1-dns/sd_image_20261229_101508.img.gz /dev/sda
```

```text
==> Checking the checksum
==> Reading the image to measure it

NAME   SIZE MODEL          TRAN
sda   29.7G STORAGE DEVICE usb
Image: /mnt/nas-unas/backups/pi4-1-dns/sd_image_20261229_101508.img.gz (31914983424 bytes uncompressed)
==> [dry run] would write the image to /dev/sda
```

The dry run does every check (device, checksum, gzip stream, size) and writes nothing. Reading the image takes a few minutes. The image size shown is what the node's card held; the card must be at least that big.

### 5. Restore

```bash
sudo jabs-dns-backup restore /mnt/nas-unas/backups/pi4-1-dns/sd_image_20261229_101508.img.gz /dev/sda
```

The command shows the target and asks you to type the device path:

```text
Everything on /dev/sda will be erased. Type the device path to continue: /dev/sda
==> Writing /dev/sda ...
31914983424 bytes (32 GB, 30 GiB) copied, 905 s, 35.3 MB/s
==> Done. Put the card back into the node.
```

Writing a 32 GB card takes roughly 15 to 20 minutes. Do not remove the card or interrupt the command while it runs: a half-written card is not usable and the command says so. `sync` runs at the end, so the card is safe to remove after "Done".

For a script, `--yes` skips the typed confirmation (the checks still run). It is refused without `--yes` when there is no terminal to ask on.

### 6. Put the card into the node

1. Power off the node, insert the card and power it on.
2. Give it a minute or two to boot, then check from another machine:

   ```bash
   ssh pi@pi4-1-dns 'hostname; systemctl is-active keepalived dns caddy'
   dig +short @pi4-1-dns example.com
   ```

3. Run `sudo jabs-dns-backup check` on the backup machine: it tests SSH, the sudo rule and the read-only helper for each node. The restored card holds whatever the node had when the image was taken, so a node that was restored from an image made before the helper existed needs `sudo jabs-dns-backup setup` again.
4. Check that the node is really healthy, not just up (an image taken from a live card can hold a stale file; images taken with `QUIESCE_NODE=true` do not):

   ```bash
   ssh pi@pi4-1-dns 'sudo journalctl -p err -b --no-pager | tail -20'
   ssh pi@pi4-1-dns 'sudo journalctl -u caddy -b --no-pager | grep -i "decoding\|invalid" | tail'
   for name in jabs immich; do curl -sI https://$name.homeport.casa | head -1; done
   ```

   Replace the names with your own. A Caddy line such as `decoding certificate metadata: invalid character` means one certificate record in `/var/lib/caddy` is damaged: move that name's folder under `.local/share/caddy/certificates/` aside and restart `caddy`; it issues a fresh certificate.

If SSH warns that the host key changed, the card does not hold the image you meant to restore; do not accept the new key until you know why.

## Card size

An image holds exactly the bytes of the card it came from, and the card you restore to must hold at least that much. Cards of the same nominal size differ slightly, and the two nodes may have different cards:

| Node | Image holds | Fits a card of |
| --- | --- | --- |
| `pi4-1-dns` | 31,914,983,424 bytes | 31,914,983,424 bytes or more |
| `pi4-2-dns` | 32,044,482,560 bytes | 32,044,482,560 bytes or more |

A card that fits one image can be too small for the other. If `restore` says "the image holds N bytes but /dev/sdX only M", use a larger card (a 64 GB card always works). The extra space is not used; the partition table is the one from the old card.

The size is also in the failure message of a run whose image check failed; on the node it is `cat /sys/block/mmcblk0/size` times 512.

## Checking an image

An image can be inspected without a card. This reads the whole file and takes a few minutes:

```bash
cd /mnt/nas-unas/backups/pi4-1-dns
sha256sum -c sd_image_20261229_101508.img.gz.sha256
gzip -dc sd_image_20261229_101508.img.gz | wc -c
```

- The first command prints `sd_image_20261229_101508.img.gz: OK` when the file is unchanged since the backup.
- The second prints the card's size in bytes. It must equal the size of the card the image came from (the table above). A larger number means the image has extra data in it and must not be used.

To see whether the filesystems in the image were clean when it was taken (takes seconds):

```bash
python3 /opt/jabs-dns-backup/image_check.py sd_image_20261229_101508.img.gz
```

It prints `ext filesystems clean` (exit status 0), or says a partition "was copied while mounted read-write" (status 1): that image was taken from a live card, is only crash-consistent and may hold a stale file. Runs since 0.9.0 with `QUIESCE_NODE=true` refuse to keep such an image, so every saved image passed this.

`gzip -t FILE` only checks that the archive is intact. To look inside, loop-mount it read-only:

```bash
gzip -dc sd_image_20261229_101508.img.gz > /tmp/node.img      # needs 32 GB free
sudo losetup --find --partscan --show --read-only /tmp/node.img
sudo mount -o ro /dev/loop30p2 /mnt                           # use the loop device printed above
ls /mnt/etc
sudo umount /mnt && sudo losetup -d /dev/loop30 && rm /tmp/node.img
```

## What `restore` refuses

| Message | Meaning and fix |
| --- | --- |
| `... is not a block device` | The path is wrong or the card is not detected. Check `lsblk`. |
| `... is not a whole disk` | You gave a partition such as `/dev/sda1`. Use `/dev/sda`. |
| `... or one of its partitions is mounted` | Run `sudo umount /dev/sda?*`. |
| `... holds the root filesystem of this machine` | This is the machine's own disk. Pick the card. |
| `the checksum does not match: the image is damaged` | The file changed after the backup (disk or NAS problem). Use another image. |
| `no ....sha256; the checksum is not checked` (warning) | The image was made before checksums, or the file was copied without it. Check it by hand first. |
| `the image is not a valid gzip stream` / `the image is empty` | An incomplete or damaged file. Use another image. |
| `the image holds N bytes but /dev/sdX only M` | The card is too small. Use a larger one. |
| `not confirmed` | The typed path did not match the device exactly. |
| `no terminal to confirm on; use --yes` | Run it in a terminal, or add `--yes`. |
| `writing failed; the card is not usable` | `dd` failed (a bad card or reader, or it was removed). Try another card or reader and repeat the restore. |

## Restoring without `jabs-dns-backup`

Any Linux machine can do the same by hand. Use the right device name; this erases it:

```bash
cd /mnt/nas-unas/backups/pi4-1-dns
sha256sum -c sd_image_20261229_101508.img.gz.sha256
gzip -dc sd_image_20261229_101508.img.gz | sudo dd of=/dev/sda bs=4M conv=fsync status=progress
sync
```

On a desktop, Raspberry Pi Imager ("Use custom") and balenaEtcher accept `.img.gz` too, but they do not check the size or the checksum against the backup, so run the checks above first.
