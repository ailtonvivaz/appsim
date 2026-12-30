"""Release guards that do not require a certificate, a token or a Git tag."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import release


class ReleaseChecks(unittest.TestCase):
    def setUp(self):
        self.version = tomllib.loads((ROOT / "Cargo.toml").read_text())["package"]["version"]
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.package = Path(temp.name)

    def test_tag_must_match_the_crate(self):
        self.assertEqual(release.version_for("v" + self.version), self.version)
        for bad in (self.version, "v" + self.version + "-rc", "v999.99.99", "v0/1/0", "main"):
            with self.assertRaises(ValueError):
                release.version_for(bad)

    def test_cask_requires_matching_name_and_bytes(self):
        name = f"appsim-{self.version}-arm64.dmg"
        image = self.package / name
        image.write_bytes(b"sample")
        sums = self.package / "SHA256SUMS"
        sums.write_text(release.manifest(self.package, [image]))
        recipe = release.cask(self.version, self.package)
        self.assertIn(release.digest(image), recipe)
        self.assertIn('binary "appsim/bin/appsim-viewer"', recipe)
        sums.write_text(sums.read_text().replace(name, "different.dmg"))
        with self.assertRaises(ValueError):
            release.cask(self.version, self.package)
        sums.write_text(release.manifest(self.package, [image]))
        image.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            release.cask(self.version, self.package)

    def test_rehash_only_after_both_signatures_pass(self):
        binaries = ["appsim", "appsim-viewer"]
        data = dict(version=self.version, platform="aarch64-apple-darwin",
                    artifacts={name: {"sha256": "old"} for name in binaries})
        path = self.package / "inventory.json"
        path.write_text(json.dumps(data))
        (self.package / "bin").mkdir()
        for name in binaries:
            (self.package / "bin" / name).write_text(name)
        with patch.object(subprocess, "run", side_effect=[None, subprocess.CalledProcessError(1, "codesign")]):
            with self.assertRaises(subprocess.CalledProcessError):
                release.refresh_signed_package(self.package, self.version)
        self.assertEqual(json.loads(path.read_text()), data)
        with patch.object(subprocess, "run") as run:
            release.refresh_signed_package(self.package, self.version)
            self.assertEqual(run.call_count, 2)
        hashes = (self.package / "SHA256SUMS").read_text()
        self.assertIn(release.digest(path), hashes)
        for name in binaries:
            checksum = release.digest(self.package / "bin" / name)
            self.assertEqual(json.loads(path.read_text())["artifacts"][name]["sha256"], checksum)
            self.assertIn(checksum, hashes)


if __name__ == "__main__":
    unittest.main()
