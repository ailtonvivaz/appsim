"""Interrupt an offline allocation on either side of its identity commit.

Requires a debug engine with test-hooks. Only the paused supervisor or the
test's own clone request is terminated. No fixture child has started yet.
"""
from contextlib import ExitStack
import ctypes
import os
import signal
import unittest

import disposal_commit
import faults
import handoff
from lifecycle import CLI, Client, EngineCase, EngineError, image, node, until


class StoragePublication(EngineCase):
    pause = faults.Faults.pause
    submit = faults.Faults.submit
    offline = disposal_commit.DisposalCommit.offline
    reconcile_twice = disposal_commit.DisposalCommit.reconcile_twice

    def tearDown(self):
        with ExitStack() as cleanup:
            cleanup.callback(self.temp.cleanup)
            cleanup.callback(super().tearDown)
            for run in self.runs:
                cleanup.callback(run.cleanup)
            self.runs.clear()

    def directory(self, run):
        return self.root / "instances" / run.target["instance"]

    def staging(self, run):
        return self.root / "instances" / (".allocating-" + run.target["generation"])

    def identities(self, base):
        result = {}
        for key, path in (("storage_id", base), ("home_id", base / "home"),
                          ("state_id", base / "state")):
            self.assertFalse(path.is_symlink())
            self.assertTrue(path.is_dir())
            info = path.stat()
            result[key] = dict(dev=info.st_dev, ino=info.st_ino)
        return result

    def check_empty(self, stage):
        self.assertEqual({entry.name for entry in stage.iterdir()}, {"home", "state"})
        for category in ("home", "state"):
            self.assertFalse(list((stage / category).iterdir()))

    def check_sibling(self):
        self.assertEqual(self.sibling.manage("status")["health"], "interactive")
        self.assertEqual(self.sibling.observer.record()["child"], self.sibling_child)
        self.assertEqual(node(self.sibling.call("tree"), "count")["label"], "1")

    def kill_supervisor(self, identity, pid):
        # Bind the signal to the generation's original process even if the
        # pause expires between observing the hook and sending the signal.
        self.assertGreater(pid, 1)
        self.assertEqual(identity["pid"], pid)
        self.assertEqual(identity["boot"], handoff.boot_id())
        self.assertNotEqual(identity, self.sibling.observer.record()["supervisor"])
        token = handoff.token_for(pid)
        handoff.verify_image(token, CLI)
        info = handoff.ProcessInfo()
        size = handoff.SYSTEM.proc_pidinfo(pid, handoff.PROC_PIDTBSDINFO, ctypes.c_uint64(0),
                                          ctypes.byref(info), ctypes.sizeof(info))
        self.assertEqual(size, ctypes.sizeof(info))
        self.assertEqual((info.pid, info.group, info.uid), (pid, pid, os.geteuid()))
        self.assertEqual(info.seconds * 1_000_000 + info.micros, identity["start_us"])
        self.assertEqual(handoff.SYSTEM.proc_signal_with_audittoken(token, signal.SIGKILL), 0)
        until(lambda: image(pid) is None)

    def interrupt(self, point, source):
        ticket = self.client.reserve()
        with ExitStack() as resources:
            with self.pause(point) as reached:
                if source is None:
                    args = dict(self.inspect("swift-uikit"), offline=True)
                    run = self.track(self.client.manage("launch", args=args, ticket=ticket))
                    hit = reached()
                else:
                    args = dict(name="copy", include_data=True)
                    proc = resources.enter_context(self.submit(self.client, "clone", ticket,
                                                               args, source.target))
                    hit = reached()
                    self.assertEqual(hit["pid"], proc.pid)
                    receipt = self.client.manage("operation", ticket=ticket)
                    self.assertEqual(receipt["state"], "dispatching")
                    run = self.track(receipt)
                    self.assertNotEqual(run.target["instance"], source.target["instance"])

                self.assertIsNone(hit["child"])
                record = run.observer.record()
                for key, value in run.target.items():
                    self.assertRegex(value, r"\A[0-9a-f]{32}\Z")
                    self.assertEqual(record[key], value)
                self.assertEqual(record["operation"], ticket)
                self.assertEqual(record["stage"], "preparing" if source is None else "cloning")
                self.assertEqual(record["bundle"], "org.appsim.fixture.counter")
                self.assertIs(record["offline"], True)
                self.assertIsNone(record["parent"])
                self.assertIsNone(record["child"])
                self.assertFalse(os.path.lexists(self.directory(run)))
                identities = self.identities(self.staging(run))
                self.check_empty(self.staging(run))
                for key, value in identities.items():
                    self.assertEqual(record[key], value if point == "allocation-recorded" else None)

                if source is None:
                    self.kill_supervisor(record["supervisor"], hit["pid"])
                else:
                    self.assertIsNone(record["supervisor"])
                    self.assertIsNone(proc.poll())
                    proc.kill()
                    self.assertEqual(proc.wait(timeout=3), -signal.SIGKILL)
                    self.assertEqual(proc.stdout.read(), b"")
                self.assertTrue(run.observer.gone())
                self.assertEqual(self.identities(self.staging(run)), identities)
        return run, ticket, identities

    def require_custody(self, run, swap):
        stage = self.staging(run)
        record = run.observer.record()
        original = self.root / "original"
        owned = self.root / "test-owned"
        if swap:
            stage.rename(original)
            for path in (stage, stage / "home", stage / "state"):
                path.mkdir(mode=0o700)
        identities = self.identities(stage)

        def blocked():
            client = Client(CLI, self.client.auth)
            with self.assertRaisesRegex(EngineError, "^cleanup_blocked$"):
                client.manage("reconcile", run.target)
            status = run.manage("status")
            self.assertEqual(status["cleanup"], "blocked")
            self.assertEqual(status["stage"], record["stage"])
            self.assertIsNone(status["confirmed_ms"])
            current = run.observer.record()
            for key in identities:
                self.assertEqual(current[key], record[key])
            self.assertFalse(os.path.lexists(self.directory(run)))
            self.assertFalse(os.path.lexists(self.root / "trash" / run.target["instance"]))
            self.assertEqual(self.identities(stage), identities)

        try:
            # Even an empty, structurally correct tree is not proof of
            # ownership. Then repeat with data whose loss would be visible.
            blocked()
            self.check_empty(stage)
            markers = {}
            for category in ("home", "state"):
                marker = stage / category / "marker"
                marker.write_bytes(category.encode())
                markers[marker] = marker.lstat()
            blocked()
            for marker, initial in markers.items():
                self.assertTrue(os.path.samestat(initial, marker.lstat()))
                self.assertEqual(marker.read_bytes(), marker.parent.name.encode())
            self.check_sibling()
        finally:
            # Only the test has authority to move the unidentified tree.
            if stage.is_dir() and not stage.is_symlink() and self.identities(stage) == identities:
                stage.rename(owned)
            if swap and not os.path.lexists(stage):
                original.rename(stage)
        return owned

    def reboot(self, run, identities):
        args = self.inspect("swift-uikit")
        del args["name"]
        target = run.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.assertIs(fresh.call("hello")["offline"], True)
        self.assertEqual(self.identities(self.directory(fresh)), identities)
        self.assertEqual(node(fresh.call("tree"), "count")["label"], "0")
        self.assertTrue(fresh.tap("increment")["dispatched"])
        self.assertEqual(node(fresh.call("tree"), "count")["label"], "1")
        return fresh

    def exercise(self, point, *, clone=False, swap=False):
        self.sibling = self.offline(Client(CLI))
        self.assertTrue(self.sibling.tap("increment")["dispatched"])
        self.sibling_child = self.sibling.observer.record()["child"]
        source = None
        if clone:
            source = self.offline(self.client)
            source.disconnect()
            source.manage("stop")
            self.client.wait(source.target, lambda s: s["stage"] == "exited")
            until(source.observer.gone)
            marker = self.directory(source) / "home/Documents/source"
            marker.write_bytes(b"retained")
            original = marker.lstat()
        run, ticket, identities = self.interrupt(point, source)
        self.check_sibling()
        recorded = point == "allocation-recorded"
        owned = None
        if not recorded or swap:
            owned = self.require_custody(run, swap)
        self.reconcile_twice(run.target, "disposed" if clone else "retained")
        status = run.manage("status")
        self.assertEqual(status["stage"], "exited")
        self.assertIsNotNone(status["confirmed_ms"])
        for key in ("spawned_ms", "channel_ms", "interactive_ms", "exit"):
            self.assertIsNone(status[key])
        self.assertFalse(os.path.lexists(self.staging(run)))
        self.assertTrue(run.observer.gone())
        self.check_sibling()
        receipt = self.client.manage("operation", ticket=ticket)
        if clone:
            self.assertEqual(receipt, dict(run.target, state="rejected", result={"error": "canceled"}))
            self.assertEqual(status["reason"], "clone_failed")
            self.assertFalse(os.path.lexists(self.directory(run)))
            self.assertEqual(source.manage("status")["storage"], "retained")
            self.assertTrue(os.path.samestat(original, marker.lstat()))
            self.assertEqual(marker.read_bytes(), b"retained")
            source.cleanup()
        else:
            self.assertEqual(receipt, dict(run.target, state="complete", result={"value": run.target}))
            self.assertEqual(status["reason"], "supervisor_lost")
            if recorded:
                self.assertEqual(self.identities(self.directory(run)), identities)
                run = self.reboot(run, identities)
            else:
                self.assertFalse(os.path.lexists(self.directory(run)))
            run.cleanup()
        self.assertEqual(run.manage("reconcile")["storage"], "disposed")
        self.assertTrue(run.observer.gone())
        self.assertEqual(self.client.manage("list"), [])
        self.assertEqual(list((self.root / "instances").iterdir()), [self.directory(self.sibling)])
        self.assertFalse(list((self.root / "trash").iterdir()))
        if owned is not None:
            for category in ("home", "state"):
                self.assertEqual((owned / category / "marker").read_bytes(), category.encode())
        self.check_sibling()

    def test_recorded_launch_publishes_the_same_directories_and_restarts(self):
        self.exercise("allocation-recorded")

    def test_recorded_clone_is_discarded_without_touching_its_source(self):
        self.exercise("allocation-recorded", clone=True)

    def test_unrecorded_launch_requires_external_custody(self):
        self.exercise("allocation-created")

    def test_unrecorded_clone_requires_external_custody(self):
        self.exercise("allocation-created", clone=True)

    def test_replaced_allocation_blocks_publication_until_restored(self):
        self.exercise("allocation-recorded", swap=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
