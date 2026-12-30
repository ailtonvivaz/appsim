"""Check local package reuse with disposable trees and no build products."""
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from package import install_package


def snapshot(root):
    entries = {}
    for path in root.rglob("*"):
        info = path.lstat()
        entries[path.relative_to(root)] = (info.st_ino, info.st_mode, info.st_size,
                                           info.st_ctime_ns, info.st_mtime_ns)
    return entries


class PackageLayout(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.stage = self.root / "stage"
        self.final = self.root / "package"
        (self.stage / "bin").mkdir(parents=True)
        (self.stage / "share/empty").mkdir(parents=True)
        for name in ("appsim", "appsim-viewer"):
            path = self.stage / "bin" / name
            path.write_bytes(b"command")
            path.chmod(0o755)
        (self.stage / "SHA256SUMS").write_bytes(b"manifest\n")

    def assert_rejected(self):
        before = snapshot(self.root)
        with self.assertRaises(RuntimeError):
            install_package(self.stage, self.final)
        self.assertEqual(snapshot(self.root), before)

    def test_first_install_and_exact_reuse(self):
        first = shutil.copytree(self.stage, self.root / "first")
        install_package(first, self.final)
        self.assertFalse(first.exists())
        before = snapshot(self.root)
        install_package(self.stage, self.final)
        self.assertEqual(snapshot(self.root), before)

    def test_linked_or_broken_root(self):
        for target in (self.stage, self.root / "missing"):
            self.final.symlink_to(target)
            self.assert_rejected()
            self.final.unlink()

    def test_existing_empty_directory_wins_install_race(self):
        real_lstat = Path.lstat
        observed = []

        def racing_lookup(path):
            if path == self.final and not observed:
                self.final.mkdir()
                observed.append(real_lstat(path))
                raise FileNotFoundError
            return real_lstat(path)

        with patch.object(Path, "lstat", racing_lookup):
            with self.assertRaisesRegex(RuntimeError, "unexpected package layout"):
                install_package(self.stage, self.final)
        self.assertTrue(os.path.samestat(observed[0], self.final.lstat()))
        self.assertEqual(list(self.final.iterdir()), [])
        self.assertTrue((self.stage / "bin/appsim").is_file())

    def test_linked_intermediate_directory(self):
        shutil.copytree(self.stage, self.final)
        (self.final / "bin").rename(self.root / "elsewhere")
        (self.final / "bin").symlink_to(self.root / "elsewhere")
        self.assert_rejected()

    def test_file_links_and_fifo(self):
        shutil.copytree(self.stage, self.final)
        target = self.stage / "SHA256SUMS"
        path = self.final / "SHA256SUMS"
        path.unlink()
        path.symlink_to(target)
        self.assert_rejected()
        path.unlink()
        os.link(target, path)
        self.assert_rejected()
        path.unlink()
        os.mkfifo(path)
        self.assert_rejected()

    def test_extra_and_missing_entries(self):
        shutil.copytree(self.stage, self.final)
        extra = self.final / ".extra"
        extra.write_bytes(b"extra")
        self.assert_rejected()
        extra.unlink()
        nested = self.final / "share/extra"
        nested.mkdir()
        self.assert_rejected()
        nested.rmdir()
        (self.final / "share/empty").rmdir()
        self.assert_rejected()

    def test_replacement_with_fifo_between_stat_and_open(self):
        shutil.copytree(self.stage, self.final)
        original_open = os.open

        def replace(name, flags, **options):
            if name == "SHA256SUMS":
                self.assertTrue(flags & os.O_NONBLOCK)
                path = self.final / name
                path.unlink()
                os.mkfifo(path)
            return original_open(name, flags, **options)

        with patch.object(os, "open", replace):
            with self.assertRaisesRegex(RuntimeError, "changed during verification"):
                install_package(self.stage, self.final)
        self.assertTrue((self.final / "SHA256SUMS").is_fifo())

    def test_missing_file_or_directory_in_its_place(self):
        shutil.copytree(self.stage, self.final)
        path = self.final / "bin/appsim"
        path.unlink()
        self.assert_rejected()
        path.mkdir()
        self.assert_rejected()

    def test_command_permissions_and_same_size_content_changes(self):
        shutil.copytree(self.stage, self.final)
        for name in ("bin/appsim", "bin/appsim-viewer", "SHA256SUMS"):
            path = self.final / name
            if name.startswith("bin/"):
                path.chmod(0o644)
                self.assert_rejected()
                path.chmod(0o755)
            path.write_bytes(b"x" * path.stat().st_size)
            self.assert_rejected()
            shutil.copyfile(self.stage / name, path)


if __name__ == "__main__":
    unittest.main()
