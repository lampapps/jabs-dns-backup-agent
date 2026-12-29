"""dns_backup.sh's setup, safety and integrity helpers, run in bash from a temporary copy of the script."""
import gzip
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from datetime import datetime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import cron_next  # noqa: E402


@unittest.skipUnless(shutil.which("bash"), "bash not available")
class ScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = self.tmp.name
        for name in ("dns_backup.sh", "VERSION", "image_check.py"):
            shutil.copy(os.path.join(ROOT, name), self.dir)
        os.mkdir(os.path.join(self.dir, "node"))
        shutil.copy(os.path.join(ROOT, "node", "jabs-dns-quiesce"), os.path.join(self.dir, "node"))
        self.bin = os.path.join(self.dir, "bin")
        os.mkdir(self.bin)

    def fake(self, name, body):
        path = os.path.join(self.bin, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/bash\n" + body + "\n")
        os.chmod(path, 0o755)

    def bash(self, code, conf="", env=None):
        if conf:
            path = os.path.join(self.dir, "dns_backup.conf")
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(conf)
            os.chmod(path, 0o600)
        script = f'set -uo pipefail\nsource "{self.dir}/dns_backup.sh"\nlog_info() {{ :; }}; log_warn() {{ echo "WARN $*"; }}\n' \
                 f'log_error() {{ echo "ERROR $*"; }}\n{code}'
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=False,
                              env={**os.environ, "PATH": self.bin + os.pathsep + os.environ["PATH"], **(env or {})})

    # ---- settings -------------------------------------------------------------------------------------------
    def test_default_settings_are_valid(self):
        self.assertEqual(self.bash("validate_config; echo rc=$?").stdout.strip(), "rc=0")

    def test_bad_settings_are_each_reported(self):
        conf = ('NODES="-oProxyCommand=x d2 d2"\nSD_DEVICE="/dev/x;reboot"\nSTOP_SERVICES="a b;c"\nREJOIN_WAIT=soon\n'
                'SSH_USER="Bad User"\nVERIFY_IMAGE=maybe\nQUIESCE_NODE=perhaps\n')
        out = self.bash("validate_config; echo rc=$?", conf).stdout
        for text in ("node host '-oProxyCommand=x'", "'d2' is listed twice", "SD_DEVICE", "service 'b;c'", "REJOIN_WAIT",
                     "SSH_USER", "VERIFY_IMAGE", "QUIESCE_NODE", "rc=1"):
            self.assertIn(text, out)

    def test_two_nodes_are_required(self):
        self.assertIn("at least two nodes", self.bash("validate_config", 'NODES="only"').stdout)

    def test_nodes_default_to_dns1_and_dns2_and_ids_follow_position(self):
        out = self.bash('echo "${NODE_HOSTS[*]}"; node_id 0; echo; node_id 2; echo; node_host DNS2',
                        'DNS1_HOST=a\nDNS2_HOST=b\n').stdout.split()
        self.assertEqual(out, ["a", "b", "DNS1", "DNS3", "b"])
        out = self.bash('echo "${NODE_HOSTS[*]}"; node_host DNS3', 'NODES="x y z"\n').stdout.split()
        self.assertEqual(out, ["x", "y", "z", "z"])

    # ---- sudoers --------------------------------------------------------------------------------------------
    def test_the_sudoers_file_allows_only_the_exact_commands_with_equals_escaped(self):
        out = self.bash("print_sudoers", 'SSH_USER=pi\nSTOP_SERVICES="keepalived dns"\n').stdout
        self.assertIn("/usr/bin/dd if\\=/dev/mmcblk0 bs\\=4M, \\", out)
        self.assertIn("/usr/bin/dd if\\=/dev/mmcblk0 bs\\=4M status\\=progress, \\", out)
        self.assertIn("/usr/bin/systemctl stop keepalived, \\", out)
        self.assertIn("/usr/bin/systemctl start dns, \\", out)
        self.assertTrue(out.rstrip().endswith("pi ALL=(root) NOPASSWD: JABS_DNS_BACKUP"))
        self.assertNotRegex(out, r"/usr/bin/(dd|systemctl)[,\s]*\\?\n")

    def test_the_sudoers_file_allows_the_read_only_helper_unless_quiescing_is_off(self):
        out = self.bash("print_sudoers", 'STOP_SERVICES="dns"\n').stdout
        self.assertIn("/usr/local/sbin/jabs-dns-quiesce ro, \\", out)
        self.assertIn("/usr/local/sbin/jabs-dns-quiesce rw\n", out)
        out = self.bash("print_sudoers", 'STOP_SERVICES="dns"\nQUIESCE_NODE=false\n').stdout
        self.assertNotIn("quiesce", out)

    def test_the_script_prints_the_sudoers_file_and_exits(self):
        result = subprocess.run(["bash", os.path.join(self.dir, "dns_backup.sh"), "--print-sudoers"],
                                capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0)
        self.assertIn("Cmnd_Alias JABS_DNS_BACKUP", result.stdout)

    def test_missing_sudo_rights_are_listed(self):
        self.fake("ssh", 'for a; do :; done; [[ "$a" == *"stop dns"* ]] && exit 1; exit 0')
        out = self.bash('SSH_OPTS=(-o BatchMode=yes); node_sudo_missing h; echo rc=$?',
                        'STOP_SERVICES="keepalived dns"\n').stdout
        self.assertIn("/usr/bin/systemctl stop dns", out)
        self.assertNotIn("stop keepalived", out)
        self.assertIn("rc=1", out)
        self.fake("ssh", "exit 0")
        self.assertEqual(self.bash("SSH_OPTS=(-o x); node_sudo_missing h; echo rc=$?").stdout.strip(), "rc=0")

    # ---- peers ----------------------------------------------------------------------------------------------
    def test_a_node_is_only_stopped_while_a_peer_is_serving(self):
        self.fake("ssh", 'exit "${PEER_OK:-0}"')
        code = 'DRY_RUN=false; SSH_OPTS=(-o x); wait_for_peer a; echo rc=$?'
        conf = 'NODES="a b"\nPEER_WAIT_SECONDS=0\n'
        self.assertIn("rc=0", self.bash(code, conf, {"PEER_OK": "0"}).stdout)
        self.assertIn("rc=1", self.bash(code, conf, {"PEER_OK": "1"}).stdout)

    def test_the_node_itself_is_not_its_own_peer(self):
        self.fake("ssh", 'echo "$*" >> "$CALLS"; exit 0')
        calls = os.path.join(self.dir, "calls")
        self.bash('DRY_RUN=false; SSH_OPTS=(); wait_for_peer a', 'NODES="a b c"\n', {"CALLS": calls})
        with open(calls, encoding="utf-8") as handle:
            text = handle.read()
        self.assertIn("pi@b", text)
        self.assertNotIn("pi@a", text)

    # ---- images ---------------------------------------------------------------------------------------------
    def make_image(self, payload, name="img.gz"):
        path = os.path.join(self.dir, name)
        subprocess.run(f'printf %s "{payload}" | gzip > {path}', shell=True, check=True)
        return path

    def test_a_good_image_passes_and_the_size_must_match(self):
        image = self.make_image("x" * 1000)
        self.assertIn("rc=0", self.bash(f"verify_image {image} 1000; echo rc=$?").stdout)
        out = self.bash(f"verify_image {image} 2000; echo rc=$?").stdout
        self.assertIn("holds 1000 bytes but the card has 2000", out)
        self.assertIn("rc=1", out)
        self.assertIn("rc=0", self.bash(f"verify_image {image}; echo rc=$?").stdout)

    def test_a_truncated_or_empty_image_fails(self):
        image = self.make_image("y" * 100000)
        with open(image, "rb+") as handle:
            data = handle.read()
            handle.seek(0)
            handle.truncate(len(data) // 2)
        self.assertIn("not a valid gzip stream", self.bash(f"verify_image {image}; echo rc=$?").stdout)
        empty = self.make_image("", "empty.gz")
        self.assertIn("the image is empty", self.bash(f"verify_image {empty}").stdout)

    def test_finalize_moves_the_image_private_with_a_checksum(self):
        image = self.make_image("z" * 500, "x.tmp")
        final = os.path.join(self.dir, "sd_image_1.img.gz")
        out = self.bash(f"umask 022; finalize_image {image} {final} 500; echo rc=$?").stdout
        self.assertIn("rc=0", out)
        self.assertFalse(os.path.exists(image))
        self.assertEqual(os.stat(final).st_mode & 0o777, 0o600)
        sidecar = final + ".sha256"
        self.assertEqual(os.stat(sidecar).st_mode & 0o777, 0o600)
        check = subprocess.run(["sha256sum", "-c", os.path.basename(sidecar)], cwd=self.dir, capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)

    def test_finalize_refuses_a_bad_image_and_leaves_nothing_behind(self):
        image = self.make_image("z" * 500, "x.tmp")
        final = os.path.join(self.dir, "sd_image_1.img.gz")
        out = self.bash(f'LAST_ERROR=""; finalize_image {image} {final} 900; echo "rc=$?"; echo "$LAST_ERROR"').stdout
        self.assertIn("rc=1", out)
        self.assertIn("image check failed", out)
        self.assertFalse(os.path.exists(image) or os.path.exists(final))

    def test_verification_can_be_turned_off(self):
        image = self.make_image("z" * 500, "x.tmp")
        final = os.path.join(self.dir, "sd_image_1.img.gz")
        self.bash(f"finalize_image {image} {final} 9999", "VERIFY_IMAGE=false\n")
        self.assertTrue(os.path.exists(final))
        self.assertFalse(os.path.exists(final + ".sha256"))

    def test_progress_lines_never_end_up_in_the_image(self):
        self.fake("ssh", 'printf "DISKDATA"; for n in 1 2 3; do '
                         'echo "${n}048576 bytes (1.0 MB, 1.0 MiB) copied, 1 s, 1.0 MB/s" >&2; sleep 0.1; done; '
                         'printf "MOREDATA"')
        image = os.path.join(self.dir, "out.img.gz")
        out = self.bash(f'SSH_OPTS=(); JABS_DASHBOARD_URL=http://x; JABS_DD_PROGRESS_INTERVAL=0\n'
                        f'log_info() {{ echo "LOG $*"; }}; jabs_event() {{ :; }}\n'
                        f'stream_image h run job DNS1 {image}; echo rc=$?').stdout
        self.assertIn("rc=0", out)
        self.assertIn("LOG Imaging DNS1: 1048576 bytes copied", out)
        data = subprocess.run(["gzip", "-dc", image], capture_output=True, check=True).stdout
        self.assertEqual(data, b"DISKDATAMOREDATA")

    # ---- clean filesystems ----------------------------------------------------------------------------------
    def make_disk(self, recover, name="disk.img.gz"):
        data = bytearray(1024 * 1024)
        data[446 + 4] = 0x83
        data[446 + 8:446 + 16] = (2048).to_bytes(4, "little") + (1024).to_bytes(4, "little")
        data[510:512] = b"\x55\xaa"
        offset = 2048 * 512 + 1024
        data = data.ljust(offset + 1024, b"\0")
        data[offset + 56:offset + 58] = (0xEF53).to_bytes(2, "little")
        data[offset + 96:offset + 100] = (0x4 if recover else 0).to_bytes(4, "little")
        path = os.path.join(self.dir, name)
        with gzip.open(path, "wb") as handle:
            handle.write(bytes(data))
        return path, len(data)

    def test_an_image_whose_journal_needs_recovery_is_refused_when_the_card_was_quiesced(self):
        image, size = self.make_disk(True, "x.tmp")
        final = os.path.join(self.dir, "sd_image_1.img.gz")
        out = self.bash(f'LAST_ERROR=""; finalize_image {image} {final} {size}; echo "rc=$?"; echo "$LAST_ERROR"').stdout
        self.assertIn("rc=1", out)
        self.assertIn("journal needs recovery", out)
        self.assertFalse(os.path.exists(image) or os.path.exists(final))

    def test_a_clean_image_is_accepted_and_a_live_one_only_warned_about_without_quiescing(self):
        image, size = self.make_disk(False, "x.tmp")
        final = os.path.join(self.dir, "sd_image_1.img.gz")
        self.assertIn("rc=0", self.bash(f"finalize_image {image} {final} {size}; echo rc=$?").stdout)
        image, size = self.make_disk(True, "y.tmp")
        final = os.path.join(self.dir, "sd_image_2.img.gz")
        out = self.bash(f"finalize_image {image} {final} {size}; echo rc=$?", "QUIESCE_NODE=false\n").stdout
        self.assertIn("WARN", out)
        self.assertIn("rc=0", out)
        self.assertTrue(os.path.exists(final))

    def test_an_image_that_cannot_be_examined_is_warned_about_not_failed(self):
        image = self.make_image("z" * 500, "x.tmp")
        final = os.path.join(self.dir, "sd_image_1.img.gz")
        out = self.bash(f"finalize_image {image} {final} 500; echo rc=$?").stdout
        self.assertIn("WARN Could not check the filesystems", out)
        self.assertIn("rc=0", out)

    # ---- read-only card -------------------------------------------------------------------------------------
    def fake_ssh(self, fail_on=""):
        self.fake("ssh", f'echo "$*" >> "{self.dir}/calls"\n[[ -n "{fail_on}" && "$*" == *"{fail_on}"* ]] && '
                         f'{{ echo "boom" >&2; exit 1; }}\necho fine')
        return os.path.join(self.dir, "calls")

    def calls(self):
        path = os.path.join(self.dir, "calls")
        if not os.path.exists(path):
            return []
        with open(path, encoding="utf-8") as handle:
            return handle.read().splitlines()

    def test_quiesce_and_resume_run_the_helper_and_track_the_node(self):
        self.fake_ssh()
        out = self.bash('SSH_OPTS=(); quiesce_node h; echo "rc=$? q=$_TRAP_QUIESCED"; resume_node; echo "rc=$? q=$_TRAP_QUIESCED"').stdout
        self.assertIn("rc=0 q=h", out)
        self.assertIn("rc=0 q=\n", out + "\n")
        calls = self.calls()
        self.assertTrue(calls[0].endswith("sudo -n /usr/local/sbin/jabs-dns-quiesce ro"), calls)
        self.assertTrue(calls[1].endswith("sudo -n /usr/local/sbin/jabs-dns-quiesce rw"), calls)

    def test_a_card_that_cannot_go_read_only_fails_but_is_still_resumed(self):
        self.fake_ssh(fail_on=" ro")
        out = self.bash('SSH_OPTS=(); LAST_ERROR=""; quiesce_node h; echo "rc=$? q=$_TRAP_QUIESCED"; echo "$LAST_ERROR"').stdout
        self.assertIn("rc=1 q=h", out)
        self.assertIn("so it was not imaged", out)
        self.assertIn("ERROR Could not make the card on h read-only: boom", out)

    def test_resume_retries_then_reports_a_card_left_read_only(self):
        self.fake_ssh(fail_on=" rw")
        out = self.bash('SSH_OPTS=(); QUIESCE_RETRY_WAIT=0; LAST_ERROR=""; _TRAP_QUIESCED=h; resume_node; echo "rc=$?"; '
                        'echo "q=$_TRAP_QUIESCED"; echo "$LAST_ERROR"').stdout
        self.assertEqual(len(self.calls()), 3)
        self.assertIn("rc=1", out)
        self.assertIn("q=\n", out + "\n")
        self.assertIn("still read-only", out)

    def test_nothing_is_run_when_quiescing_is_off_or_in_a_dry_run(self):
        self.fake_ssh()
        self.bash("SSH_OPTS=(); quiesce_node h; resume_node", "QUIESCE_NODE=false\n")
        self.bash("SSH_OPTS=(); DRY_RUN=true; quiesce_node h; resume_node")
        self.assertEqual(self.calls(), [])

    def image_node_flow(self, fail_on=""):
        """image_node for one node against a fake ssh that logs each command and answers dd with data."""
        self.fake("ssh", f'echo "$*" >> "{self.dir}/calls"\n'
                         f'[[ -n "{fail_on}" && "$*" == *"{fail_on}"* ]] && exit 1\n'
                         '[[ "$*" == *"dd if="* ]] && printf DATA\n[[ "$*" == *"cat /sys"* ]] && echo 8\nexit 0')
        conf = (f'NODES="n1 n2"\nBACKUP_BASE_DIR={self.dir}/nas\nFAILOVER_WAIT=0\nREJOIN_WAIT=0\nPEER_WAIT_SECONDS=0\n'
                'VERIFY_IMAGE=false\nSTOP_SERVICES="dns caddy"\n')
        result = self.bash('SSH_OPTS=(); LAST_ERROR=""; image_node n1 DNS1; echo "rc=$?"; echo "$LAST_ERROR"', conf)
        return result.stdout, [line.split()[-1] if "dd if" not in line else "dd" for line in self.calls()
                               if "is-active" not in line and "cat /sys" not in line]

    def test_the_card_is_read_only_only_while_it_is_copied(self):
        out, steps = self.image_node_flow()
        self.assertIn("rc=0", out)
        self.assertEqual(steps, ["dns", "caddy", "ro", "dd", "rw", "caddy", "dns"])

    def test_a_card_that_stays_writable_is_not_imaged_and_the_services_come_back(self):
        out, steps = self.image_node_flow(fail_on=" ro")
        self.assertIn("rc=1", out)
        self.assertNotIn("dd", steps)
        self.assertEqual(steps, ["dns", "caddy", "ro", "rw", "caddy", "dns"])
        self.assertIn("so it was not imaged", out)

    def test_the_exit_trap_puts_an_interrupted_card_back_read_write(self):
        self.fake_ssh()
        self.bash("SSH_OPTS=(); _EXIT_ALERT_DONE=true; _TRAP_QUIESCED=h")
        self.assertTrue(self.calls()[-1].endswith("jabs-dns-quiesce rw"), self.calls())

    def test_the_helper_on_a_node_is_current_outdated_or_missing(self):
        with open(os.path.join(self.dir, "node", "jabs-dns-quiesce"), "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
        for reply, expected in ((f"{digest}  -", "current"), ("0" * 64 + "  -", "outdated"), ("", "missing")):
            self.fake("ssh", f'echo "{reply}"')
            self.assertEqual(self.bash("SSH_OPTS=(); node_helper_state h").stdout, expected + "\n")

    def test_the_card_size_comes_from_sysfs_sectors(self):
        self.fake("ssh", 'echo 100 ')
        self.assertEqual(self.bash("SSH_OPTS=(); device_bytes h").stdout, "51200")
        self.fake("ssh", "echo nope")
        self.assertEqual(self.bash("SSH_OPTS=(); device_bytes h").stdout, "")

    # ---- retention ------------------------------------------------------------------------------------------
    def images(self, count, age_days):
        folder = os.path.join(self.dir, "nas")
        os.makedirs(folder, exist_ok=True)
        for n in range(count):
            path = os.path.join(folder, f"sd_image_2026010{n}_000000.img.gz")
            open(path, "w", encoding="utf-8").close()
            stamp = datetime.now().timestamp() - age_days * 86400
            os.utime(path, (stamp, stamp))
        return folder

    def pruned(self, folder, conf):
        out = self.bash(f'prune_candidates "{folder}" | tr "\\0" "\\n"', conf).stdout
        return [os.path.basename(line) for line in out.splitlines()]

    def test_the_newest_images_are_kept_however_old(self):
        folder = self.images(4, 400)
        self.assertEqual(self.pruned(folder, "IMAGE_KEEP_MIN=3\nIMAGE_RETENTION_DAYS=90\n"),
                         ["sd_image_20260100_000000.img.gz"])
        self.assertEqual(self.pruned(folder, "IMAGE_KEEP_MIN=4\n"), [])

    def test_young_images_stay_until_the_count_limit(self):
        folder = self.images(5, 1)
        self.assertEqual(self.pruned(folder, "IMAGE_KEEP_MIN=1\nIMAGE_RETENTION_DAYS=90\n"), [])
        self.assertEqual(self.pruned(folder, "IMAGE_KEEP_MIN=1\nIMAGE_RETENTION_DAYS=90\nIMAGE_KEEP_COUNT=3\n"),
                         ["sd_image_20260101_000000.img.gz", "sd_image_20260100_000000.img.gz"])

    # ---- lock -----------------------------------------------------------------------------------------------
    def test_a_second_run_cannot_take_the_lock(self):
        flock = shutil.which("flock")
        if not flock:
            self.skipTest("flock not available")
        os.makedirs(os.path.join(self.dir, "state"))
        holder = subprocess.Popen(["bash", "-c", f'exec 8>>"{self.dir}/state/lock"; {flock} 8; exec sleep 30'])
        self.addCleanup(holder.kill)
        threading.Event().wait(0.5)
        self.assertIn("rc=1", self.bash("acquire_lock; echo rc=$?").stdout)
        holder.kill()
        holder.wait()
        self.assertIn("rc=0", self.bash("acquire_lock; echo rc=$?").stdout)

    def test_sourcing_the_script_does_not_run_it(self):
        self.assertEqual(self.bash("echo sourced").stdout.strip(), "sourced")


class CronNextTests(unittest.TestCase):
    NOW = datetime(2026, 12, 21, 14, 0)  # a Monday

    def test_weekly_schedule(self):
        self.assertEqual(cron_next.next_run("0 1 * * 2", self.NOW), datetime(2026, 12, 22, 1, 0))

    def test_later_today_and_a_step(self):
        self.assertEqual(cron_next.next_run("*/20 * * * *", self.NOW), datetime(2026, 12, 21, 14, 20))
        self.assertEqual(cron_next.next_run("30 18 * * *", self.NOW), datetime(2026, 12, 21, 18, 30))

    def test_sunday_is_zero_or_seven_and_lists_and_ranges_work(self):
        self.assertEqual(cron_next.next_run("0 3 * * 7", self.NOW), datetime(2026, 12, 27, 3, 0))
        self.assertEqual(cron_next.next_run("5 4 * * 1-5", self.NOW), datetime(2026, 12, 22, 4, 5))
        self.assertEqual(cron_next.next_run("0 0 1,15 * *", self.NOW), datetime(2027, 1, 1, 0, 0))

    def test_day_of_month_or_weekday_when_both_are_set(self):
        self.assertEqual(cron_next.next_run("0 0 25 * 2", self.NOW), datetime(2026, 12, 22, 0, 0))

    def test_malformed_expressions_are_rejected(self):
        for bad in ("", "* * * *", "61 * * * *", "* * * * mon", "*/0 * * * *", "0 0 31 2 *"):
            with self.assertRaises(ValueError, msg=bad):
                cron_next.next_run(bad, self.NOW)


if __name__ == "__main__":
    unittest.main()
