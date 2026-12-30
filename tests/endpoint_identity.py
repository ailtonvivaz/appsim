"""Endpoint ownership across interrupted publication and cleanup. Debug test-hooks only."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
import signal
import socket
import stat
import tempfile
import unittest

import reconcile_commit
from lifecycle import CLI, Client, EngineCase, EngineError, image, node, until


def identity(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    data = None
    if stat.S_ISREG(info.st_mode):
        data = path.read_bytes()
    elif stat.S_ISLNK(info.st_mode):
        data = os.readlink(path)
    return info.st_dev, info.st_ino, info.st_mode, info.st_nlink, data


class EndpointIdentity(EngineCase):
    pause = reconcile_commit.ReconcileCommit.pause
    submit = reconcile_commit.ReconcileCommit.submit
    interrupt = reconcile_commit.ReconcileCommit.interrupt
    start = reconcile_commit.ReconcileCommit.start
    endpoints = reconcile_commit.ReconcileCommit.endpoints

    def setUp(self):
        key = "APPSIM_RUST_ROOT"
        if key in os.environ:
            self.addCleanup(os.environ.__setitem__, key, os.environ[key])
        else:
            self.addCleanup(os.environ.pop, key, None)
        super().setUp()
        self.addCleanup(self.temp.cleanup)

    def tearDown(self):
        with ExitStack() as cleanup:
            cleanup.callback(super().tearDown)
            for run in self.runs:
                cleanup.callback(run.cleanup)
            self.runs.clear()

    def inventory(self, run):
        return {path: identity(path) for path in self.endpoints(run)}

    def start_sibling(self):
        self.sibling = self.start(Client(CLI))
        self.assertTrue(self.sibling.tap("increment")["dispatched"])
        self.assertEqual(node(self.sibling.call("tree"), "count")["label"], "1")
        self.neighbors = self.inventory(self.sibling)
        self.child = self.sibling.observer.record()["child"]

    def check_sibling(self):
        self.assertEqual(self.inventory(self.sibling), self.neighbors)
        self.assertEqual(self.sibling.observer.record()["child"], self.child)
        self.sibling.manage("renew", ticket=self.sibling.client.reserve())
        self.assertEqual(node(self.sibling.call("tree"), "count")["label"], "1")

    def lose_supervisor(self, run):
        record = run.observer.record()
        self.assertEqual(record["bundle"], "org.appsim.fixture.counter")
        self.assertNotEqual(record["supervisor"], self.sibling.observer.record()["supervisor"])
        run.observer.signal("supervisor", signal.SIGKILL)
        pids = [record[role]["pid"] for role in ("supervisor", "parent", "child") if record[role]]
        until(lambda: all(image(pid) is None for pid in pids), timeout=8)

    def lost_run(self):
        self.start_sibling()
        run = self.start(self.client)
        original = self.inventory(run)
        self.assertNotIn(None, original.values())
        self.lose_supervisor(run)
        self.assertEqual(self.inventory(run), original)
        return run

    def recovered(self, run):
        status = run.manage("reconcile")
        self.assertEqual((status["stage"], status["cleanup"]), ("exited", "complete"))
        self.assertTrue(run.observer.gone())
        self.check_sibling()

    @contextmanager
    def substitute(self, path, kind, other=None):
        with tempfile.TemporaryDirectory(dir=self.root) as directory, ExitStack() as restore:
            saved = Path(directory) / "original"
            if os.path.lexists(path):
                path.rename(saved)
                restore.callback(saved.replace, path)
            else:
                restore.callback(path.unlink, missing_ok=True)
            if kind == "socket":
                listener = restore.enter_context(socket.socket(socket.AF_UNIX))
                previous = os.getcwd()
                try:
                    # Relative names also fit Darwin's sun_path under long worktrees.
                    os.chdir(self.root)
                    listener.bind(path.name)
                finally:
                    os.chdir(previous)
                path.chmod(0o700)
                listener.listen(2)
            elif kind == "peer":
                path.write_bytes(saved.read_bytes() if other is None else other)
                path.chmod(0o600)
            elif kind == "swap":
                other.rename(path)
                restore.callback(path.replace, other)
                saved.rename(other)
                restore.callback(other.replace, saved)
            else:
                self.assertEqual(kind, "dangling")
                path.symlink_to("absent")
            yield

    def test_lost_run_rejects_substitutes_before_removing_any_entry(self):
        run = self.lost_run()
        control, live, peer = self.endpoints(run)
        original = self.inventory(run)
        for path, kind, other in [(live, "socket", None), (peer, "peer", None),
                                  (control, "dangling", None), (peer, "dangling", None),
                                  (control, "swap", live)]:
            with self.subTest(entry=path.suffix, kind=kind):
                with self.substitute(path, kind, other):
                    changed = self.inventory(run)
                    self.assertNotEqual(changed[path][:2], original[path][:2])
                    with self.assertRaisesRegex(EngineError, "^cleanup_blocked$"):
                        run.manage("reconcile")
                    self.assertEqual(self.inventory(run), changed)
                    self.assertEqual(run.manage("status")["cleanup"], "blocked")
                self.assertEqual(self.inventory(run), original)
                self.check_sibling()
        self.recovered(run)

    def test_loss_after_recording_before_peer_publication(self):
        self.start_sibling()

        def entries():
            return {p.name for p in self.root.iterdir()
                    if not p.name.startswith(("registry.sqlite-", "wait-", "hit-"))}

        before = entries()
        with self.pause("endpoints-recorded") as reached:
            args = dict(self.inspect(), offline=True)
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve()))
            self.assertEqual(reached()["pid"], run.observer.record()["supervisor"]["pid"])
            self.assertFalse(os.path.lexists(self.endpoints(run)[2]))
            self.lose_supervisor(run)
        self.recovered(run)
        self.assertEqual(entries(), before)

    def remaining(self, run, original):
        current = self.inventory(run)
        present = [path for path, info in current.items() if info is not None]
        self.assertEqual(len(present), 2)
        for path in present:
            self.assertEqual(current[path], original[path])
        self.assertNotEqual(run.manage("status")["cleanup"], "complete")
        return present

    def test_loss_after_first_unlink(self):
        run = self.lost_run()
        original = self.inventory(run)
        with self.pause("endpoint-removed") as reached:
            with self.submit(self.client, "reconcile", "", target=run.target) as proc:
                try:
                    self.assertEqual(reached()["pid"], proc.pid)
                    self.remaining(run, original)
                    self.interrupt(proc, reached)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait(timeout=3)
        self.remaining(run, original)
        self.recovered(run)

    def test_recheck_remaining_entries_after_first_unlink(self):
        run = self.lost_run()
        original = self.inventory(run)
        with ExitStack() as restore, ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("endpoint-removed") as reached:
                pending = pool.submit(run.manage, "reconcile")
                reached()
                for path in self.remaining(run, original):
                    kind = "socket" if path.is_socket() else "peer"
                    restore.enter_context(self.substitute(path, kind))
                changed = self.inventory(run)
            with self.assertRaisesRegex(EngineError, "^cleanup_blocked$"):
                pending.result(timeout=5)
            self.assertEqual(self.inventory(run), changed)
            self.assertEqual(run.manage("status")["cleanup"], "blocked")
        self.recovered(run)

    def test_terminal_record_never_authorizes_unlink(self):
        self.start_sibling()
        run = self.start(self.client)
        control, live, peer = self.endpoints(run)
        prior = peer.read_bytes()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        disposer = Client(CLI, run.manage("grant", args={"role": "dispose"})["auth"])
        args = self.inspect()
        del args["name"]
        actions = [(self.client, "reconcile", {}), (self.client, "relaunch", args),
                   (self.client, "clone", {"name": "copy", "include_data": True}),
                   (disposer, "dispose", {})]
        for path, kind, other in [(control, "socket", None), (live, "dangling", None),
                                  (peer, "peer", prior)]:
            with self.substitute(path, kind, other):
                changed = self.inventory(run)
                for owner, cmd, fields in actions:
                    ticket = "" if cmd == "reconcile" else owner.reserve()
                    with self.assertRaisesRegex(EngineError, "^unsafe_storage$", msg=(kind, cmd)):
                        reply = owner.manage(cmd, run.target, fields, ticket)
                        if cmd in ("relaunch", "clone"):
                            self.track(reply)
                            if cmd == "relaunch":
                                self.runs.remove(run)
                    self.assertEqual(self.inventory(run), changed)
                    if ticket:
                        self.assertEqual(owner.manage("operation", ticket=ticket)["state"], "reserved")
                        owner.manage("cancel", ticket=ticket)
            self.check_sibling()
        self.recovered(run)


if __name__ == "__main__":
    unittest.main(verbosity=2)
