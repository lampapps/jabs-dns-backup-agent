"""The README's Documentation table must point at real files, and README headings keep the JABS order."""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ORDER = ["Requirements", "Install", "Configuration", "Usage", "How it works", "Dashboard integration (optional)",
         "Email alerts", "Logs and troubleshooting", "Security", "Development", "License"]


class Docs(unittest.TestCase):
    def test_links_resolve(self):
        for md in [ROOT / "README.md", ROOT / "AGENTS.md", *(ROOT / "docs").glob("*.md")]:
            for target in re.findall(r"\]\(([^)#]+)(?:#[^)]*)?\)", md.read_text()):
                if target.startswith(("http", "mailto")) or target.startswith("../"):
                    continue
                with self.subTest(file=md.name, target=target):
                    self.assertTrue((md.parent / target).exists())

    def test_readme_heading_order(self):
        headings = re.findall(r"^## (.+)$", (ROOT / "README.md").read_text(), re.M)
        known = [h for h in headings if h in ORDER]
        self.assertEqual(known, sorted(known, key=ORDER.index))


if __name__ == "__main__":
    unittest.main()
