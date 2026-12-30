"""Interrupt recovery immediately after the terminal commit in a debug engine."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
from pathlib import Path
import signal
import subprocess
import tempfile
from threading import Barrier
import unittest

import faults
from lifecycle import CLI, Client, EngineCase, EngineError, Run, image, node, until


class RecoveryClient(Client):
    """Put same-named sentinels in the caller's cwd, outside the engine root."""

    def __init__(self, auth, directory):
        super().__init__(CLI, auth)
        self.directory = directory

    def process(self, mode):
        return subprocess.Popen([self.executable, mode], cwd=self.directory,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE)


class ReconcileCommit(EngineCase):
    pause = faults.Faults.pause
    submit = faults.Faults.submit
    interrupt = faults.Faults.interrupt

    def setUp(self):
        key = "APPSIM_RUST_ROOT"
        if key in os.environ:
            self.addCleanup(os.environ.__setitem__, key, os.environ[key])
        else:
            self.addCleanup(os.environ.pop, key, None)
        super().setUp()
        self.addCleanup(self.temp.cleanup)
        outside = tempfile.TemporaryDirectory(prefix="appsim-caller-")
        self.addCleanup(outside.cleanup)
        self.outside = Path(outside.name)

    def tearDown(self):
        # Still clean up the sibling if recovery of the interrupted run fails.
        with ExitStack() as cleanup:
            cleanup.callback(super().tearDown)
            for run in self.runs:
                cleanup.callback(run.cleanup)
            self.runs.clear()

    def fresh(self):
        return RecoveryClient(self.client.auth, self.outside)

    def start(self, owner):
        args = dict(self.inspect(), offline=True)
        target = owner.manage("launch", args=args, ticket=owner.reserve())
        run = Run(owner, target, self.root)
        self.runs.append(run)
        return run.ready()

    def endpoints(self, run):
        generation = run.target["generation"]
        return [self.root / f"{generation}.{suffix}"
                for suffix in ("manage.sock", "live.sock", "peer")]

    def inventory(self, run):
        control, live, peer = self.endpoints(run)
        self.assertTrue(control.is_socket() and live.is_socket() and peer.is_file())
        return (control.lstat().st_ino, live.lstat().st_ino, peer.lstat().st_ino, peer.read_bytes())

    def check_neighbors(self):
        self.assertEqual(self.inventory(self.sibling), self.sibling_files)
        self.assertEqual(self.sibling.observer.record()["child"], self.sibling_child)
        self.assertEqual(self.sibling.manage("status")["health"], "interactive")
        self.assertEqual(node(self.sibling.call("tree"), "count")["label"], "1")
        for path, inode in self.sentinels.items():
            self.assertEqual(path.lstat().st_ino, inode)
            self.assertEqual(path.read_bytes(), b"outside")

    def interrupted(self):
        self.sibling = self.start(Client(CLI))
        self.assertTrue(self.sibling.tap("increment")["dispatched"])
        self.assertEqual(node(self.sibling.call("tree"), "count")["label"], "1")
        self.sibling_files = self.inventory(self.sibling)
        self.sibling_child = self.sibling.observer.record()["child"]
        run = self.start(self.client)
        original = self.inventory(run)
        self.sentinels = {}
        for endpoint in self.endpoints(run):
            path = self.outside / endpoint.name
            path.write_bytes(b"outside")
            self.sentinels[path] = path.lstat().st_ino

        record = run.observer.record()
        self.assertEqual(record["bundle"], "org.appsim.fixture.counter")
        self.assertNotEqual(record["supervisor"], self.sibling.observer.record()["supervisor"])
        run.observer.signal("supervisor", signal.SIGKILL)
        pids = [record[role]["pid"] for role in ("supervisor", "parent", "child")]
        until(lambda: all(image(pid) is None for pid in pids), timeout=8)
        self.assertEqual(self.inventory(run), original)
        self.sibling.manage("renew", ticket=self.sibling.client.reserve())
        with self.pause("reconcile-terminal") as reached:
            with self.submit(self.fresh(), "reconcile", "", target=run.target) as first:
                try:
                    hit = reached()
                    self.assertEqual(hit["pid"], first.pid)
                    self.assertIsNone(hit["child"])
                    # Take the inventory before any other CLI invocation
                    # has a chance to repair the first caller's publication.
                    residue = [p.name for p in self.endpoints(run) if os.path.lexists(p)]
                    status = self.fresh().manage("status", run.target)
                    self.assertEqual(status["stage"], "exited")
                    self.assertEqual(status["cleanup"], "complete")
                    self.assertIsNotNone(status["confirmed_ms"])
                    self.check_neighbors()
                    self.interrupt(first, reached)
                    self.assertEqual(first.returncode, -signal.SIGKILL)
                finally:
                    if first.poll() is None:
                        first.kill()
                        first.wait(timeout=3)
        self.assertEqual(residue, [], "complete was observable with stale endpoints")
        self.assertTrue(run.observer.gone())
        return run, status

    def test_relaunch_without_an_intervening_reconcile(self):
        run, status = self.interrupted()
        client = self.fresh()
        args = self.inspect()
        del args["name"]
        ticket = client.reserve()
        try:
            target = client.manage("relaunch", run.target, args, ticket)
        except EngineError:
            # An already-admitted replacement owns cleanup even on reply loss.
            receipt = client.manage("operation", ticket=ticket)
            if receipt.get("instance") == run.target["instance"] and receipt.get("generation"):
                self.runs[self.runs.index(run)] = Run(client, receipt, self.root)
            raise
        fresh = Run(client, target, self.root)
        self.runs[self.runs.index(run)] = fresh
        fresh.ready()
        self.assertEqual(target["instance"], run.target["instance"])
        self.assertNotEqual(target["generation"], run.target["generation"])
        self.assertEqual(client.manage("previous", run.target)["confirmed_ms"], status["confirmed_ms"])
        with self.assertRaisesRegex(EngineError, "^stale_generation$"):
            run.manage("reconcile")
        self.assertFalse(any(os.path.lexists(p) for p in self.endpoints(run)))
        self.inventory(fresh)
        self.assertEqual(node(fresh.call("tree"), "count")["label"], "0")
        self.check_neighbors()

    def test_concurrent_recovery_preserves_the_committed_result(self):
        run, status = self.interrupted()
        barrier = Barrier(2, timeout=5)

        def recover():
            client = self.fresh()
            barrier.wait()
            return client.manage("reconcile", run.target)

        with ThreadPoolExecutor(max_workers=2) as pool:
            jobs = [pool.submit(recover) for _ in range(2)]
            for job in jobs:
                reply = job.result(timeout=10)
                reply.pop("held", None)
                self.assertEqual(reply, status)
        self.assertTrue(run.observer.gone())
        self.check_neighbors()


if __name__ == "__main__":
    unittest.main(verbosity=2)
