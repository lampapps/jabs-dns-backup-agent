"""Tests for ctl.sh and the deploy scripts (install, bootstrap, update)."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GIT_ENV = {
    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@t",
}


def run(args, cwd=None, env=None, check=False):
    full_env = {**os.environ, **GIT_ENV, **(env or {})}
    return subprocess.run(args, cwd=cwd, env=full_env, capture_output=True, text=True, check=check)


class ScriptsParse(unittest.TestCase):
    def test_bash_syntax(self):
        for script in ["dns_backup.sh", "ctl.sh", "deploy/install.sh", "deploy/bootstrap.sh",
                       "deploy/update.sh", "deploy/command.sh"]:
            with self.subTest(script=script):
                self.assertEqual(run(["bash", "-n", str(ROOT / script)]).returncode, 0)
                self.assertTrue(os.access(ROOT / script, os.X_OK))

    def test_the_node_helper_is_posix_sh_and_executable(self):
        helper = ROOT / "node/jabs-dns-quiesce"
        self.assertEqual(run(["sh", "-n", str(helper)]).returncode, 0)
        self.assertTrue(os.access(helper, os.X_OK))
        self.assertTrue(helper.read_text(encoding="utf-8").startswith("#!/bin/sh\n"))

    @unittest.skipUnless(shutil.which("shellcheck"), "shellcheck not installed")
    def test_shellcheck_node_helper(self):
        result = run(["shellcheck", "-S", "warning", "node/jabs-dns-quiesce"], cwd=ROOT)
        self.assertEqual(result.returncode, 0, result.stdout)

    @unittest.skipUnless(shutil.which("shellcheck"), "shellcheck not installed")
    def test_shellcheck_deploy(self):
        result = run(["shellcheck", "-S", "error", "deploy/install.sh", "deploy/bootstrap.sh",
                      "deploy/update.sh", "deploy/command.sh"], cwd=ROOT)
        self.assertEqual(result.returncode, 0, result.stdout)


class Ctl(unittest.TestCase):
    def test_help_and_version(self):
        out = run([str(ROOT / "ctl.sh"), "help"])
        self.assertEqual(out.returncode, 0)
        self.assertIn("jabs-dns-backup restore", out.stdout)
        version = (ROOT / "VERSION").read_text().strip()
        self.assertEqual(run([str(ROOT / "ctl.sh"), "version"]).stdout.strip(), version)

    def test_unknown_command(self):
        self.assertEqual(run([str(ROOT / "ctl.sh"), "bogus"]).returncode, 2)

    def test_restore_refuses_missing_image(self):
        if os.geteuid() != 0:
            self.skipTest("restore needs root")
        out = run([str(ROOT / "ctl.sh"), "restore", "/nonexistent.img.gz", "/dev/null"])
        self.assertNotEqual(out.returncode, 0)


class Install(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin, self.cron = self.tmp / "bin", self.tmp / "cron"
        self.base = [str(ROOT / "deploy/install.sh"), "--bin-dir", str(self.bin), "--cron-dir", str(self.cron)]

    def test_wrapper_and_cron(self):
        out = run(self.base + ["--schedule", "0 1 * * 2"])
        self.assertEqual(out.returncode, 0, out.stderr)
        wrapper = (self.bin / "jabs-dns-backup").read_text()
        self.assertIn(f'APP_DIR="{ROOT}"', wrapper)
        self.assertNotIn("@APP_DIR@", wrapper)
        self.assertNotIn("@COMMAND@", wrapper)
        cron = (self.cron / "jabs-dns-backup").read_text()
        self.assertIn(f"0 1 * * 2 root {self.bin}/jabs-dns-backup run", cron)
        self.assertEqual(oct((self.cron / "jabs-dns-backup").stat().st_mode & 0o777), "0o644")

    def test_rerun_keeps_schedule_and_no_schedule_removes(self):
        run(self.base + ["--schedule", "0 1 * * 2"])
        run(self.base)
        self.assertTrue((self.cron / "jabs-dns-backup").exists())
        run(self.base + ["--no-schedule"])
        self.assertFalse((self.cron / "jabs-dns-backup").exists())

    def test_bad_schedule_rejected(self):
        for bad in ["* * *", "61 1 * * 2", "0 1 * * 2; rm -rf /", "a b c d e"]:
            with self.subTest(bad=bad):
                self.assertNotEqual(run(self.base + ["--schedule", bad]).returncode, 0)
        self.assertFalse(self.bin.exists())

    def test_uninstall(self):
        run(self.base + ["--schedule", "0 1 * * 2"])
        self.assertEqual(run(self.base + ["--uninstall"]).returncode, 0)
        self.assertFalse((self.bin / "jabs-dns-backup").exists())
        self.assertFalse((self.cron / "jabs-dns-backup").exists())

    def test_render_only(self):
        out = run([str(ROOT / "deploy/install.sh"), "--render-only", str(self.tmp / "r"),
                   "--schedule", "*/5 * * * *"])
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertTrue((self.tmp / "r/cron.jabs-dns-backup").exists())


class Bootstrap(unittest.TestCase):
    def test_dry_run(self):
        out = run(["bash", str(ROOT / "deploy/bootstrap.sh"), "--dry-run", "--no-deps", "--yes",
                   "--ref", "v9.9.9", "--dir", "/tmp/jabs-dns-bootstrap-test"])
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("--branch v9.9.9", out.stdout)
        self.assertIn("jabs-dns-backup setup", out.stdout)
        self.assertFalse(Path("/tmp/jabs-dns-bootstrap-test").exists())

    def test_bad_arguments(self):
        for args in (["--dir", "relative"], ["--ref", "a b"], ["--schedule", "bad"]):
            with self.subTest(args=args):
                self.assertNotEqual(run(["bash", str(ROOT / "deploy/bootstrap.sh"), "--dry-run",
                                         "--no-deps"] + args).returncode, 0)


class Update(unittest.TestCase):
    """update.sh against a local origin; tags are created and moved there."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.origin = self.tmp / "origin"
        self.work = self.tmp / "work"
        self.app = self.tmp / "app"
        run(["git", "init", "-q", "-b", "main", str(self.origin)], check=True)
        self.commit("0.1.0")
        run(["git", "tag", "v0.1.0"], cwd=self.origin, check=True)
        run(["git", "clone", "-q", "--branch", "v0.1.0", str(self.origin), str(self.app)], check=True)
        self.env = {"JABS_DNS_TEST": "1"}

    def commit(self, version):
        files = {
            "VERSION": version + "\n",
            "dns_backup.sh": '#!/bin/bash\n[ "${1:-}" = --help ] && exit 0\n',
            "ctl.sh": "#!/bin/bash\n",
        }
        for name, text in files.items():
            (self.origin / name).write_text(text)
            (self.origin / name).chmod(0o755)
        (self.origin / "deploy").mkdir(exist_ok=True)
        shutil.copy(ROOT / "deploy/install.sh", self.origin / "deploy/install.sh")
        shutil.copy(ROOT / "deploy/update.sh", self.origin / "deploy/update.sh")
        shutil.copy(ROOT / "deploy/command.sh", self.origin / "deploy/command.sh")
        shutil.copy(ROOT / "cron_next.py", self.origin / "cron_next.py")
        run(["git", "add", "-A"], cwd=self.origin, check=True)
        run(["git", "commit", "-q", "-m", version], cwd=self.origin, check=True)

    def update(self, *args):
        return run(["bash", str(self.app / "deploy/update.sh"), *args], env=self.env)

    def version(self):
        return (self.app / "VERSION").read_text().strip()

    def test_check_reports(self):
        self.commit("0.2.0")
        run(["git", "tag", "v0.2.0"], cwd=self.origin, check=True)
        out = self.update("--check")
        self.assertIn("installed: 0.1.0", out.stdout)
        self.assertIn("newest release: v0.2.0", out.stdout)
        self.assertEqual(self.version(), "0.1.0")

    def test_update_to_newest_tag(self):
        self.commit("0.2.0")
        run(["git", "tag", "v0.2.0"], cwd=self.origin, check=True)
        out = self.update()
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(self.version(), "0.2.0")
        self.assertIn("v0.2.0", (self.app / "state/seen_tags").read_text())

    def test_moved_tag_refused(self):
        self.commit("0.2.0")
        run(["git", "tag", "v0.2.0"], cwd=self.origin, check=True)
        self.assertEqual(self.update("v0.2.0").returncode, 0)
        run(["git", "checkout", "-q", "--detach", "v0.1.0"], cwd=self.app, check=True)
        self.commit("0.2.1")
        run(["git", "tag", "-f", "v0.2.0"], cwd=self.origin, check=True)
        out = self.update("v0.2.0")
        self.assertNotEqual(out.returncode, 0)
        self.assertEqual(self.version(), "0.1.0")

    def test_refuses_local_changes_and_branch(self):
        self.commit("0.2.0")
        run(["git", "tag", "v0.2.0"], cwd=self.origin, check=True)
        (self.app / "VERSION").write_text("hacked\n")
        self.assertNotEqual(self.update().returncode, 0)
        run(["git", "checkout", "-q", "VERSION"], cwd=self.app, check=True)
        run(["git", "checkout", "-q", "-b", "dev"], cwd=self.app, check=True)
        self.assertNotEqual(self.update().returncode, 0)
        self.assertEqual(self.version(), "0.1.0")

    def test_broken_release_is_rolled_back(self):
        (self.origin / "dns_backup.sh").write_text("#!/bin/bash\nif then\n")
        run(["git", "commit", "-qam", "broken"], cwd=self.origin, check=True)
        (self.origin / "VERSION").write_text("0.2.0\n")
        run(["git", "commit", "-qam", "0.2.0"], cwd=self.origin, check=True)
        run(["git", "tag", "v0.2.0"], cwd=self.origin, check=True)
        self.assertNotEqual(self.update().returncode, 0)
        self.assertEqual(self.version(), "0.1.0")


if __name__ == "__main__":
    unittest.main()
