"""Observe simulated Security calls inside offline, disposable UIKit apps."""
import os
import plistlib
import stat
import unittest

from lifecycle import EngineCase, node, until


SUCCESS = 0
NOT_AVAILABLE = -25291
DUPLICATE = -25299
NOT_FOUND = -25300
DECODE = -26275


class Keychain(EngineCase):
    def start(self, previous=None):
        args = dict(self.inspect("keychain"), offline=True)
        if previous is None:
            reply = self.client.manage("launch", args=args, ticket=self.client.reserve())
        else:
            del args["name"]
            reply = previous.manage("relaunch", args=args, ticket=self.client.reserve())
            self.assertEqual(reply["instance"], previous.target["instance"])
            self.assertNotEqual(reply["generation"], previous.target["generation"])
            self.runs.remove(previous)
        run = self.track(reply).ready()
        self.assertIs(run.call("hello")["offline"], True)
        self.assertEqual(node(run.call("tree"), "receipt")["label"], "ready")
        run.actions = 0
        return run

    def stop(self, run):
        run.disconnect()
        run.manage("stop")
        status = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        self.assertEqual(status["cleanup"], "complete")
        return run

    def clone(self, run, name, **options):
        args = dict(name=name, include_data=True, **options)
        copy = self.track(run.manage("clone", args=args, ticket=self.client.reserve()))
        self.assertEqual(copy.manage("status")["reason"], "cloned")
        return copy

    def store(self, run):
        return self.root / "instances" / run.target["instance"] / "state" / "keychain.plist"

    def press(self, run, operation, status=SUCCESS, detail="none"):
        self.assertTrue(run.tap(operation)["dispatched"])
        run.actions += 1
        receipt = node(run.call("tree"), "receipt")["label"]
        self.assertEqual(receipt, f"{operation} {run.actions} {status} {detail}")

    def reject_all(self, run, status):
        # Reads must not return cached items, and writes must not repair,
        # replace or populate a file the process cannot safely identify.
        for operation in ("read", "update", "delete", "add", "read-key", "create-key"):
            self.press(run, operation, status)
        self.assertEqual(run.manage("status")["health"], "interactive")

    def test_add_duplicate_update_delete_and_relaunch(self):
        run = self.start()
        self.press(run, "read", NOT_FOUND)
        self.press(run, "update", NOT_FOUND)
        self.press(run, "delete", NOT_FOUND)
        self.press(run, "add", detail="first")
        self.press(run, "read", detail="first")
        self.press(run, "update")
        self.press(run, "add", DUPLICATE)
        self.press(run, "read", detail="updated")
        info = self.store(run).lstat()
        self.assertTrue(stat.S_ISREG(info.st_mode))
        self.assertEqual(stat.S_IMODE(info.st_mode), 0o600)
        self.assertEqual(info.st_nlink, 1)
        run = self.start(self.stop(run))
        self.press(run, "read", detail="updated")
        self.press(run, "delete")
        self.press(run, "read", NOT_FOUND)
        self.press(run, "delete", NOT_FOUND)
        run = self.start(self.stop(run))
        self.press(run, "read", NOT_FOUND)

    def test_permanent_key_and_generic_item_follow_explicit_clone_consent(self):
        source = self.start()
        self.press(source, "add", detail="first")
        self.press(source, "read-key", NOT_FOUND)
        self.press(source, "create-key", detail="created")
        self.press(source, "read-key", detail="matched")
        self.stop(source)
        default = self.clone(source, "default")
        included = self.clone(source, "included", include_keychain=True)
        self.assertFalse(self.store(default).exists())
        self.assertFalse(self.store(source).samefile(self.store(included)))

        default = self.start(default)
        self.press(default, "read", NOT_FOUND)
        self.press(default, "read-key", NOT_FOUND)
        self.stop(default)
        included = self.start(included)
        self.press(included, "read-key", detail="matched")
        self.press(included, "read", detail="first")
        self.press(included, "update")
        self.press(included, "read", detail="updated")
        self.stop(included)
        source = self.start(source)
        self.press(source, "read-key", detail="matched")
        self.press(source, "read", detail="first")

    def test_open_store_rejects_a_different_inode_even_for_identical_bytes(self):
        run = self.start()
        self.press(run, "add", detail="first")
        path = self.store(run)
        first = path.read_bytes()
        self.press(run, "update")
        self.press(run, "read", detail="updated")
        current = path.read_bytes()
        self.assertTrue(first != current)
        saved = self.root / "original"
        for same_bytes, replacement in ((True, current), (False, first)):
            with self.subTest(same_bytes=same_bytes):
                path.rename(saved)
                try:
                    path.write_bytes(replacement)
                    path.chmod(0o600)
                    inode = path.stat().st_ino
                    self.assertNotEqual(inode, saved.stat().st_ino)
                    self.reject_all(run, NOT_AVAILABLE)
                    self.assertEqual(path.lstat().st_ino, inode)
                    self.assertTrue(path.read_bytes() == replacement)
                    self.assertTrue(saved.read_bytes() == current)
                finally:
                    saved.replace(path)
                self.press(run, "read", detail="updated")

        # The reverse substitution keeps the inode but changes its bytes.
        inode = path.stat().st_ino
        path.write_bytes(first)
        try:
            self.assertEqual(path.stat().st_ino, inode)
            self.reject_all(run, NOT_AVAILABLE)
            self.assertEqual(path.lstat().st_ino, inode)
            self.assertTrue(path.read_bytes() == first)
        finally:
            path.write_bytes(current)
        self.press(run, "read", detail="updated")

    def test_links_do_not_redirect_storage_to_an_accessible_sentinel(self):
        run = self.start()
        self.press(run, "add", detail="first")
        path = self.store(run)
        data = path.read_bytes()
        # Keep the sentinel inside the app's own writable documents so the
        # sandbox cannot hide a failure to reject links in the store itself.
        sentinel = path.parent.parent / "home/Documents/sentinel"
        os.link(path, sentinel)
        try:
            self.reject_all(run, NOT_AVAILABLE)
            self.assertTrue(path.samefile(sentinel))
            self.assertTrue(sentinel.read_bytes() == data)
        finally:
            sentinel.unlink()
        self.press(run, "read", detail="first")
        saved = self.root / "original"
        path.rename(saved)
        try:
            sentinel.write_bytes(data)
            inode = sentinel.stat().st_ino
            path.symlink_to(sentinel)
            self.reject_all(run, NOT_AVAILABLE)
            run = self.start(self.stop(run))
            self.reject_all(run, NOT_AVAILABLE)
            self.assertTrue(path.is_symlink())
            self.assertEqual(path.readlink(), sentinel)
            self.assertEqual(sentinel.stat().st_ino, inode)
            self.assertTrue(sentinel.read_bytes() == data)
        finally:
            saved.replace(path)
        run = self.start(self.stop(run))
        self.press(run, "read", detail="first")

    def test_malformed_store_is_not_reinitialized_on_relaunch(self):
        run = self.start()
        self.press(run, "add", detail="first")
        path = self.store(run)
        valid = path.read_bytes()
        for malformed in (b"broken fixture", plistlib.dumps({"not": "an item list"})):
            self.stop(run)
            path.write_bytes(malformed)
            inode = path.stat().st_ino
            run = self.start(run)
            self.reject_all(run, DECODE)
            self.assertEqual(path.lstat().st_ino, inode)
            self.assertTrue(path.read_bytes() == malformed)
        self.stop(run)
        path.write_bytes(valid)
        run = self.start(run)
        self.press(run, "read", detail="first")
        self.press(run, "update")
        self.press(run, "read", detail="updated")


if __name__ == "__main__":
    unittest.main(verbosity=2)
