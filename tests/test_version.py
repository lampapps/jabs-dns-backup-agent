"""VERSION file handling in dns_backup.sh (stdlib unittest, runs the script's own reader in bash)."""
import os
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "dns_backup.sh")


def _reader() -> str:
    """The script's own lines that set SCRIPT_VERSION."""
    text = open(SCRIPT, encoding="utf-8").read()
    match = re.search(r"^SCRIPT_VERSION=.*?^readonly SCRIPT_VERSION$", text, re.S | re.M)
    assert match, "version reader not found in dns_backup.sh"
    return match.group(0)


@unittest.skipUnless(shutil.which("bash"), "bash not available")
class VersionTests(unittest.TestCase):
    def _run(self, content):
        with tempfile.TemporaryDirectory() as tmp:
            if content is not None:
                with open(os.path.join(tmp, "VERSION"), "w", encoding="utf-8") as handle:
                    handle.write(content)
            result = subprocess.run(
                ["bash", "-c", 'set -uo pipefail; SCRIPT_DIR="$1"; ' + _reader() + '; echo "$SCRIPT_VERSION"', "x", tmp],
                capture_output=True, text=True, check=True)
        return result.stdout.strip(), result.stderr

    def test_the_shipped_version_file_is_valid(self):
        with open(os.path.join(ROOT, "VERSION"), encoding="utf-8") as handle:
            self.assertRegex(handle.read().strip(), r"^\d+\.\d+\.\d+$")

    def test_reads_the_number_ignoring_whitespace(self):
        self.assertEqual(self._run("  1.2.3 \n\n")[0], "1.2.3")

    def test_missing_or_malformed_reads_as_unknown_with_a_warning(self):
        for content in (None, "v1.2\n", ""):
            version, err = self._run(content)
            self.assertEqual(version, "unknown")
            self.assertIn("VERSION file missing or malformed", err)


if __name__ == "__main__":
    unittest.main()
