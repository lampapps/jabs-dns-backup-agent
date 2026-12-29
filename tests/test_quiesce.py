"""node/jabs-dns-quiesce, run from a temporary copy that points at fake mounts, sysrq file and commands."""
import os
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELPER = os.path.join(ROOT, "node", "jabs-dns-quiesce")
MOUNTS = ("/dev/mmcblk0p2 / ext4 rw,noatime 0 0\n"
          "/dev/mmcblk0p1 /boot/firmware vfat rw,relatime 0 0\n"
          "tmpfs /run tmpfs rw,nosuid 0 0\n"
          "/dev/loop1 /snap/core/1 squashfs ro,nodev 0 0\n")


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def write(path, text):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


@unittest.skipUnless(shutil.which("sh") and shutil.which("awk"), "sh and awk not available")
class QuiesceHelperTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = self.tmp.name
        self.bin = os.path.join(self.dir, "bin")
        os.mkdir(self.bin)
        self.mounts = os.path.join(self.dir, "mounts")
        self.sysrq = os.path.join(self.dir, "sysrq")
        self.state = os.path.join(self.dir, "state")
        self.calls = os.path.join(self.dir, "calls")
        self.busy = os.path.join(self.dir, "busy")
        write(self.mounts, MOUNTS)
        write(self.sysrq, "")
        self.fake("sync", "")
        self.fake("systemctl", 'echo "systemctl $*" >> "$CALLS"')
        self.fake("systemd-run", 'echo "systemd-run $*" >> "$CALLS"')
        self.fake("mount", '''echo "mount $*" >> "$CALLS"
mp="$3"
case "$2" in
  remount,ro) [ -e "$BUSY" ] && [ "$mp" = / ] && { echo "mount point is busy" >&2; exit 32; }
              sed -i "s|^\\(\\S* $mp \\S* \\)rw,|\\1ro,|" "$MOUNTS" ;;
  remount,rw) sed -i "s|^\\(\\S* $mp \\S* \\)ro,|\\1rw,|" "$MOUNTS" ;;
esac''')
        text = read(HELPER)
        for name, value in (("PATH", f"{self.bin}:/usr/bin:/bin"), ("MOUNTS", self.mounts), ("SYSRQ", self.sysrq),
                            ("STATE", self.state), ("WAIT", "2"), ("WANT_UID", str(os.getuid())), ("SELF", "/fake/self")):
            text, count = re.subn(rf"^{name}=.*$", f"{name}={value}", text, flags=re.M)
            self.assertEqual(count, 1, name)
        self.script = os.path.join(self.dir, "quiesce")
        write(self.script, text)
        os.chmod(self.script, os.stat(self.script).st_mode | stat.S_IXUSR)

    def fake(self, name, body):
        path = os.path.join(self.bin, name)
        write(path, "#!/bin/bash\n" + body + "\n")
        os.chmod(path, 0o755)

    def run_helper(self, *args):
        env = {**os.environ, "CALLS": self.calls, "MOUNTS": self.mounts, "BUSY": self.busy}
        return subprocess.run(["sh", self.script, *args], capture_output=True, text=True, check=False, env=env)

    def recorded(self):
        return read(self.calls) if os.path.exists(self.calls) else ""

    def rw_mounts(self):
        return [line.split()[1] for line in read(self.mounts).splitlines()
                if line.startswith("/dev/") and "rw" in line.split()[3].split(",")]

    def test_a_plain_remount_makes_every_card_filesystem_read_only_and_rw_undoes_it(self):
        result = self.run_helper("ro")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("read-only: / /boot/firmware", result.stdout)
        self.assertEqual(self.rw_mounts(), [])
        calls = self.recorded()
        self.assertIn("mount -o remount,ro /boot/firmware", calls)
        self.assertIn("systemd-run --quiet --unit=jabs-dns-quiesce-watchdog --on-active=10800 /fake/self rw", calls)
        self.assertEqual(read(self.sysrq), "")
        self.assertTrue(os.path.exists(self.state))

        result = self.run_helper("rw")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(self.rw_mounts()), ["/", "/boot/firmware"])
        self.assertFalse(os.path.exists(self.state))
        self.assertIn("systemctl stop jabs-dns-quiesce-watchdog.timer", self.recorded())

    def test_files_open_for_writing_fall_back_to_the_emergency_remount(self):
        write(self.busy, "")

        def kernel():
            while not read(self.sysrq):
                time.sleep(0.05)
            write(self.mounts, MOUNTS.replace("rw,", "ro,"))

        watcher = threading.Thread(target=kernel, daemon=True)
        watcher.start()
        result = self.run_helper("ro")
        watcher.join(5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("emergency remount", result.stdout)
        self.assertEqual(read(self.sysrq).strip(), "u")
        self.assertEqual(self.rw_mounts(), [])

    def test_a_remount_the_kernel_refuses_fails_and_says_so(self):
        write(self.busy, "")
        result = self.run_helper("ro")
        self.assertEqual(result.returncode, 1)
        self.assertIn("still read-write: /", result.stderr)
        self.assertTrue(os.path.exists(self.state), "the state stays so rw can put things back")

    def test_nothing_to_do_is_not_an_error(self):
        write(self.mounts, MOUNTS.replace("rw,", "ro,"))
        self.assertIn("nothing is mounted read-write", self.run_helper("ro").stdout)
        result = self.run_helper("rw")
        self.assertEqual(result.returncode, 0)
        self.assertIn("nothing to undo", result.stdout)

    def test_a_failed_rw_keeps_the_state_and_fails(self):
        self.assertEqual(self.run_helper("ro").returncode, 0)
        self.fake("mount", "exit 32")
        result = self.run_helper("rw")
        self.assertEqual(result.returncode, 1)
        self.assertIn("could not remount read-write", result.stderr)
        self.assertTrue(os.path.exists(self.state))

    def test_only_ro_and_rw_are_accepted(self):
        self.assertEqual(self.run_helper("reboot").returncode, 2)
        self.assertEqual(self.run_helper().returncode, 2)

    @unittest.skipIf(os.getuid() == 0, "needs a non-root user")
    def test_it_refuses_to_run_unprivileged(self):
        write(self.script, read(self.script).replace(f"WANT_UID={os.getuid()}", "WANT_UID=0"))
        result = self.run_helper("ro")
        self.assertEqual(result.returncode, 1)
        self.assertIn("run as root", result.stderr)


if __name__ == "__main__":
    unittest.main()
