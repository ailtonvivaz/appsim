"""Replace a real file or directory while an offline clone is paused. Debug test-hooks only."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
import ctypes
import os
import signal
import sqlite3
import unittest

import data
import disposal_commit
import faults
from lifecycle import CLI, LIB, Client, EngineCase, EngineError, node


class CloneIdentity(EngineCase):
    pause = faults.Faults.pause
    submit = faults.Faults.submit
    interrupt = faults.Faults.interrupt
    offline = disposal_commit.DisposalCommit.offline
    reconcile_twice = disposal_commit.DisposalCommit.reconcile_twice
    stop = data.Storage.stop
    path = data.Storage.path
    clone = data.Storage.clone

    def setUp(self):
        key = "APPSIM_RUST_ROOT"
        if key in os.environ:
            self.addCleanup(os.environ.__setitem__, key, os.environ[key])
        else:
            self.addCleanup(os.environ.pop, key, None)
        super().setUp()

    def tearDown(self):
        with ExitStack() as cleanup:
            cleanup.callback(self.temp.cleanup)
            cleanup.callback(super().tearDown)
            for run in self.runs:
                cleanup.callback(run.cleanup)
            self.runs.clear()

    def check_sibling(self):
        self.assertEqual(self.sibling.observer.record()["child"], self.child)
        self.assertEqual(self.sibling.manage("status")["health"], "interactive")
        self.sibling.manage("renew", ticket=self.sibling.client.reserve())
        self.assertEqual(node(self.sibling.call("tree"), "count")["label"], "1")

    def check_open(self, pid, marker):
        # The hook can fire for any file. Prove the copier already holds
        # this fixture's original file before changing its directory entry.
        holders = (ctypes.c_int * 4)()
        size = LIB.proc_listpidspath(2, os.getpgid(pid), os.fsencode(marker),
                                    0, holders, ctypes.sizeof(holders))
        self.assertEqual(size, ctypes.sizeof(ctypes.c_int))
        self.assertEqual(holders[0], pid)

    @contextmanager
    def replace(self, path, directory, contents=b"foreign"):
        saved = self.root / "original"
        foreign = self.root / "foreign"
        if directory:
            foreign.mkdir(mode=0o700)
        sentinel = foreign / "sentinel" if directory else foreign
        sentinel.write_bytes(contents)
        sentinel.chmod(0o600)
        original, replacement, marker = path.lstat(), foreign.lstat(), sentinel.lstat()
        self.assertFalse(os.path.samestat(original, replacement))
        if not directory:
            self.assertEqual(original.st_size, replacement.st_size)

        def preserved():
            self.assertTrue(os.path.samestat(original, saved.lstat()))
            self.assertTrue(os.path.samestat(replacement, path.lstat()))
            current = path / "sentinel" if directory else path
            self.assertTrue(os.path.samestat(marker, current.lstat()))
            self.assertEqual(current.read_bytes(), contents)
            if directory:
                self.assertEqual(list(path.iterdir()), [current])
            else:
                self.assertEqual(saved.read_bytes(), b"trusted")

        path.rename(saved)
        try:
            foreign.rename(path)
            preserved()
            yield preserved, sentinel, marker
        finally:
            if os.path.lexists(path) and os.path.samestat(replacement, path.lstat()):
                path.rename(foreign)
            if path.parent.is_dir() and not os.path.lexists(path):
                saved.rename(path)

    def source_pair(self):
        self.sibling = self.offline(Client(CLI))
        self.child = self.sibling.observer.record()["child"]
        self.assertTrue(self.sibling.tap("increment")["dispatched"])
        source = self.stop(self.offline(self.client))
        marker = self.path(source) / "home/Documents/!marker"
        marker.write_bytes(b"trusted")
        marker.chmod(0o600)
        self.check_sibling()
        return source, marker

    def pending(self, source, ticket):
        receipt = self.client.manage("operation", ticket=ticket)
        self.assertEqual(receipt["state"], "dispatching")
        destination = self.track(receipt)
        self.assertNotIn(destination.target["instance"],
                         (source.target["instance"], self.sibling.target["instance"]))
        self.assertEqual(destination.manage("status")["stage"], "cloning")
        return destination

    def entries(self, run):
        database = self.root / "registry.sqlite"
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as db:
            return set(db.execute("SELECT proof FROM clone_entries WHERE generation=?",
                                  (run.target["generation"],)))

    def copied(self, source, ticket, marker):
        destination = self.pending(source, ticket)
        path = self.path(destination) / "home/Documents" / marker.name
        self.assertTrue(path.is_file() and not path.is_symlink())
        self.assertFalse(os.path.samestat(marker.lstat(), path.lstat()))
        self.assertEqual(path.read_bytes(), marker.read_bytes())
        entries = self.entries(destination)
        self.assertTrue(entries)
        return destination, path, entries

    def exercise(self, *, directory):
        source, marker = self.source_pair()
        original = marker.lstat()
        args = dict(name="copy", include_data=True)
        ticket = self.client.reserve()
        with ExitStack() as restore, ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("cloning") as reached:
                job = pool.submit(source.manage, "clone", args=args, ticket=ticket)
                hit = reached()
                self.assertIsNone(hit["child"])
                destination = self.pending(source, ticket)
                self.check_open(hit["pid"], marker)
                docs = self.path(destination) / "home/Documents"
                self.assertTrue(docs.is_dir() and not docs.is_symlink())
                self.assertFalse(os.path.lexists(docs / marker.name))
                swap = self.replace(docs if directory else marker, directory)
                preserved, sentinel, foreign = restore.enter_context(swap)
            error = "cleanup_blocked" if directory else "unsafe_storage"
            with self.assertRaisesRegex(EngineError, f"^{error}$"):
                job.result(timeout=8)
            preserved()
            status = destination.manage("status")
            self.assertNotEqual(status["reason"], "cloned")
            self.assertNotEqual(status["storage"], "retained")
            self.assertIsNone(status["interactive_ms"])
            receipt = self.client.manage("operation", ticket=ticket)
            self.assertIn(receipt["state"], ("dispatching", "rejected"))
            self.check_sibling()
            if directory:
                # A new caller must also refuse to delete the substituted
                # directory, even after the original copier has exited.
                fresh = Client(CLI, self.client.auth)
                with self.assertRaisesRegex(EngineError, "^cleanup_blocked$"):
                    fresh.manage("reconcile", destination.target)
                status = destination.manage("status")
                self.assertEqual(status["cleanup"], "blocked")
                self.assertNotEqual(status["storage"], "retained")
                self.assertNotEqual(fresh.manage("operation", ticket=ticket)["state"], "complete")
                preserved()

        self.reconcile_twice(destination.target, "disposed")
        receipt = self.client.manage("operation", ticket=ticket)
        self.assertEqual(receipt["state"], "rejected")
        self.assertEqual(source.manage("clone", args=args, ticket=ticket), receipt)
        self.assertFalse(os.path.lexists(self.path(destination)))
        self.assertFalse(os.path.lexists(self.root / "trash" / destination.target["instance"]))
        self.assertEqual(source.manage("status")["storage"], "retained")
        self.assertTrue(os.path.samestat(original, marker.lstat()))
        self.assertEqual(marker.read_bytes(), b"trusted")

        # Reuse only the name, with a fresh ticket and a new destination.
        clean = self.clone(source, args["name"])
        self.assertNotEqual(clean.target["instance"], destination.target["instance"])
        copied = self.path(clean) / "home/Documents" / marker.name
        self.assertFalse(os.path.samestat(original, copied.lstat()))
        self.assertEqual(copied.read_bytes(), b"trusted")
        self.assertTrue(os.path.samestat(foreign, sentinel.lstat()))
        self.assertEqual(sentinel.read_bytes(), b"foreign")
        self.check_sibling()

    def test_replaced_source_file_cannot_publish_stale_contents(self):
        self.exercise(directory=False)

    def test_replaced_destination_directory_survives_rollback_and_recovery(self):
        self.exercise(directory=True)

    def test_interrupted_copy_retains_proof_until_the_original_file_returns(self):
        source, marker = self.source_pair()
        ticket = self.client.reserve()
        args = dict(name="copy", include_data=True)
        with self.pause("clone-copied") as reached:
            with self.submit(self.client, "clone", ticket, args, source.target) as proc:
                try:
                    self.assertEqual(reached()["pid"], proc.pid)
                    destination, copied, entries = self.copied(source, ticket, marker)
                    original = copied.lstat()
                    self.interrupt(proc, reached)
                    self.assertEqual(proc.returncode, -signal.SIGKILL)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait(timeout=3)

        # Replace only after the copier is dead. Matching bytes, path and
        # permissions cannot authorize deleting a different file.
        with self.replace(copied, False, copied.read_bytes()) as (preserved, sentinel, foreign):
            fresh = Client(CLI, self.client.auth)
            with self.assertRaisesRegex(EngineError, "^cleanup_blocked$"):
                fresh.manage("reconcile", destination.target)
            status = destination.manage("status")
            self.assertEqual((status["stage"], status["cleanup"]), ("cloning", "blocked"))
            self.assertEqual(fresh.manage("operation", ticket=ticket),
                             dict(destination.target, state="dispatching"))
            self.assertEqual(self.entries(destination), entries)
            preserved()
            self.check_sibling()

            # Publishing another generation must retire only its own rows.
            second = self.client.reserve()
            with ThreadPoolExecutor(max_workers=1) as pool:
                with self.pause("clone-copied") as reached:
                    job = pool.submit(source.manage, "clone", ticket=second,
                                      args=dict(name="independent", include_data=True))
                    reached()
                    clean, _, _ = self.copied(source, second, marker)
                self.assertEqual(job.result(timeout=8), clean.target)
            self.assertEqual(clean.manage("status")["reason"], "cloned")
            self.assertEqual(self.entries(clean), set())
            self.assertEqual(self.entries(destination), entries)
            preserved()

        self.assertTrue(os.path.samestat(original, copied.lstat()))
        with ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("removed") as reached:
                job = pool.submit(destination.manage, "reconcile")
                reached()
                self.assertEqual(destination.manage("status")["storage"], "disposing")
                self.assertEqual(self.entries(destination), entries)
            self.assertEqual(job.result(timeout=8)["storage"], "disposed")
        self.assertEqual(self.entries(destination), set())
        self.assertEqual(self.client.manage("operation", ticket=ticket),
                         dict(destination.target, state="rejected", result={"error": "canceled"}))
        self.assertTrue(os.path.samestat(foreign, sentinel.lstat()))
        self.assertEqual(sentinel.read_bytes(), b"trusted")
        self.assertEqual(marker.read_bytes(), b"trusted")
        self.check_sibling()

    def test_preference_status_change_keeps_identical_bytes(self):
        self.preference_update("status")

    def test_preference_content_change_with_restored_mtime_blocks_publication(self):
        self.preference_update("bytes")

    def test_preference_mode_change_blocks_publication(self):
        self.preference_update("mode")

    def test_preference_mtime_change_blocks_publication(self):
        self.preference_update("mtime")

    def preference_update(self, change):
        source, marker = self.source_pair()
        relative = "home/Library/Preferences"
        prefix = "org.appsim.copy-test.appsim-"
        prefs = self.path(source) / relative
        prefs.mkdir(parents=True, exist_ok=True)
        original = prefs / (prefix + source.target["instance"] + ".plist")
        original.write_bytes(b"original")
        original.chmod(0o600)
        ticket = self.client.reserve()
        with ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("clone-copied") as reached:
                job = pool.submit(source.manage, "clone", args=dict(name="copy", include_data=True),
                                  ticket=ticket)
                reached()
                destination, _, _ = self.copied(source, ticket, marker)
                copied = self.path(destination) / relative / (prefix + destination.target["instance"] + ".plist")
                self.assertEqual(copied.read_bytes(), b"original")
                before = original.lstat()
                if change == "bytes":
                    original.write_bytes(b"modified")
                if change == "mode":
                    original.chmod(0o400)
                mtime = before.st_mtime_ns + (1_000_000_000 if change == "mtime" else 0)
                os.utime(original, ns=(before.st_atime_ns, mtime))
                after = original.lstat()
                self.assertTrue(os.path.samestat(before, after))
                self.assertEqual(before.st_size, after.st_size)
                self.assertEqual(after.st_mtime_ns, mtime)
                self.assertNotEqual(before.st_ctime_ns, after.st_ctime_ns)
            if change == "status":
                self.assertEqual(job.result(timeout=8)["instance"], destination.target["instance"])
                self.assertEqual(destination.manage("status")["reason"], "cloned")
                self.assertEqual(copied.read_bytes(), b"original")
            else:
                with self.assertRaisesRegex(EngineError, "^unsafe_storage$"):
                    job.result(timeout=8)
                self.assertEqual(destination.manage("status")["storage"], "disposed")
                self.assertFalse(os.path.lexists(self.path(destination)))
        self.assertEqual(self.entries(destination), set())
        self.assertEqual(original.read_bytes(), b"modified" if change == "bytes" else b"original")
        self.check_sibling()

    def test_same_size_in_place_edit_after_copy_prevents_publication(self):
        self.same_length_edit(change_source=True)

    def test_same_size_destination_edit_prevents_publication(self):
        self.same_length_edit(change_source=False)

    def same_length_edit(self, *, change_source):
        source, marker = self.source_pair()
        original = marker.lstat()
        ticket = self.client.reserve()
        args = dict(name="copy", include_data=True)
        with ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("clone-copied") as reached:
                job = pool.submit(source.manage, "clone", args=args, ticket=ticket)
                reached()
                destination, copied, _ = self.copied(source, ticket, marker)
                edited = marker if change_source else copied
                before = edited.lstat()
                with edited.open("r+b") as file:
                    self.assertEqual(file.write(b"changed"), original.st_size)
                    file.flush()
                    os.fsync(file.fileno())
                self.assertTrue(os.path.samestat(before, edited.lstat()))
                self.assertEqual(edited.stat().st_size, original.st_size)
                self.assertEqual((copied if change_source else marker).read_bytes(), b"trusted")
            with self.assertRaisesRegex(EngineError, "^unsafe_storage$"):
                job.result(timeout=8)
        self.assertEqual(self.client.manage("operation", ticket=ticket),
                         dict(destination.target, state="rejected", result={"error": "unsafe_storage"}))
        self.assertEqual(destination.manage("status")["storage"], "disposed")
        self.assertEqual(self.entries(destination), set())
        self.assertFalse(os.path.lexists(self.path(destination)))
        self.assertTrue(os.path.samestat(original, marker.lstat()))
        expected = b"changed" if change_source else b"trusted"
        self.assertEqual(marker.read_bytes(), expected)
        fresh = self.clone(source, args["name"])
        self.assertEqual((self.path(fresh) / "home/Documents" / marker.name).read_bytes(), expected)
        self.assertEqual(self.entries(fresh), set())
        self.check_sibling()


if __name__ == "__main__":
    unittest.main(verbosity=2)
