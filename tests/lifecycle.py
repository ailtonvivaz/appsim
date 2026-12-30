"""Local macOS recovery tests. Uses only the CLI and appsim-owned fixtures.

The separate observer reads test state to choose fault points and verifies
PIDs with libproc before signaling. Client calls use only the public protocol.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import ctypes
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "examples"))
from counter import Client, EngineError, center, exchange, node

CLI = Path(os.environ.get("APPSIM_CLI", ROOT / "target/debug/appsim")).resolve()
LIB = ctypes.CDLL("/usr/lib/libproc.dylib")


def image(pid):
    buf = ctypes.create_string_buffer(4096)
    n = LIB.proc_pidpath(pid, buf, len(buf))
    return Path(os.fsdecode(buf.value)) if n > 0 else None


def count_fds(pid):
    # Darwin PROC_PIDLISTFDS, entries are one int32 and one uint32.
    data = ctypes.create_string_buffer(8 * 4096)
    used = LIB.proc_pidinfo(pid, 1, 0, data, len(data))
    if not 0 < used < len(data) or used % 8:
        raise RuntimeError("cannot enumerate descriptors")
    return used // 8


def until(predicate, timeout=8):
    end = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= end:
            raise AssertionError(f"condition missed {timeout}s deadline")
        time.sleep(0.02)


class Observer:
    def __init__(self, root, target):
        self.root = root
        self.target = target

    def record(self):
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            row = db.execute("SELECT record FROM instances WHERE id=?", (self.target["instance"],)).fetchone()
            return json.loads(row[0])

    def signal(self, role, number):
        record = self.record()
        pid = record[role]["pid"]
        expected = CLI
        if role == "child":
            expected = self.root / "instances" / record["instance"] / "app.app" / record["executable"]
        if image(pid) != expected or record["generation"] != self.target["generation"]:
            raise AssertionError("test process identity changed")
        os.kill(pid, number)

    def gone(self):
        record = self.record()
        for role in ["child", "parent", "supervisor"]:
            identity = record[role]
            if identity and image(identity["pid"]) is not None:
                return False
        return not list(self.root.glob(record["generation"] + ".*"))


def snapshot(tree):
    # Only the sequence belongs to a particular read. Compare the complete
    # observation, including geometry, coverage and optional web metadata.
    return {key: value for key, value in tree.items() if key != "sequence"}


class Run:
    def __init__(self, client, target, root):
        self.client = client
        self.target = {k: target[k] for k in ("instance", "generation")}
        self.observer = Observer(root, self.target)
        self.proc = None

    def manage(self, cmd, **kwargs):
        return self.client.manage(cmd, self.target, **kwargs)

    def ready(self):
        # Allow a cold fixture to use the engine's two-minute launch budget.
        # Client.wait still fails immediately on exit and renews the lease.
        self.client.wait(self.target, lambda s: s["health"] == "interactive", limit=120)
        return self

    def call(self, cmd, args=None, ticket=""):
        if self.proc is None:
            self.proc = self.client.process("control")
            self.call("hello")
        return exchange(self.proc, 2, self.client.auth, cmd, self.target, args, ticket)

    def tap(self, identifier, ticket=None):
        tree = self.call("tree")
        x, y = center(node(tree, identifier))
        return self.call("touch", dict(x=x, y=y, revision=tree["geometry"]["revision"]),
                         ticket or self.client.reserve())

    def disconnect(self):
        if self.proc is not None:
            self.proc.stdin.close()
            self.proc.wait(timeout=6)
            self.proc.stdout.close()
            self.proc = None

    def cleanup(self):
        self.disconnect()
        end = time.monotonic() + 12
        while time.monotonic() < end:
            try:
                status = self.manage("reconcile")
                if status["storage"] == "disposed":
                    break
                if status["stage"] != "exited":
                    self.manage("stop")
                else:
                    self.client.close(self.target)
                    break
            except EngineError as error:
                if str(error) not in ("busy", "not_ready", "disconnected", "parent_lost", "cleanup_blocked"):
                    raise
            time.sleep(0.05)
        else:
            raise AssertionError("cleanup did not complete")
        until(self.observer.gone)


class EngineCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="appsim-test-", dir=ROOT / "build")
        self.root = Path(self.temp.name)
        os.environ["APPSIM_RUST_ROOT"] = str(self.root)
        self.client = Client(CLI)
        self.runs = []

    def tearDown(self):
        for run in reversed(self.runs):
            run.cleanup()
        self.assertFalse(list((self.root / "instances").glob("*")))
        self.assertFalse(list((self.root / "trash").glob("*")))
        self.assertFalse(list(self.root.glob("*.sock")))
        self.temp.cleanup()

    def inspect(self, mode="normal"):
        path = str(ROOT / "build/fixtures" / mode / "Counter.app")
        inspection = self.client.manage("inspect", args={"path": path})
        return dict(path=path, build=inspection["build"], name=secrets.token_hex(4))

    def track(self, target):
        run = Run(self.client, target, self.root)
        self.runs.append(run)
        return run

    def launch(self, mode="normal"):
        args = self.inspect(mode)
        return self.track(self.client.manage("launch", args=args, ticket=self.client.reserve()))


class Lifecycle(EngineCase):
    def test_duplicate_launch_and_claim_race(self):
        args = self.inspect()
        ticket = self.client.reserve()
        def submit(value):
            try:
                return self.client.manage("launch", args=args, ticket=value)
            except EngineError as e:
                return str(e)
        with ThreadPoolExecutor(max_workers=3) as pool:
            replies = list(pool.map(submit, [ticket] * 3))
        receipt = self.client.manage("operation", ticket=ticket)
        run = self.track(receipt).ready()
        for reply in replies:
            self.assertEqual(reply["generation"], receipt["generation"])
        self.assertEqual(len(self.client.manage("list")), 1)
        with self.assertRaisesRegex(EngineError, "conflict"):
            self.client.manage("launch", args=dict(args, name="different"), ticket=ticket)
        args["name"] += "-second"
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(submit, [self.client.reserve(), self.client.reserve()]))
        winner, = [x for x in results if isinstance(x, dict)]
        self.track(winner).ready()
        self.assertIn("conflict", results)
        self.assertEqual(node(run.call("tree"), "count")["label"], "0")

    def test_lost_tap_duplicate_and_cancel(self):
        run = self.launch().ready()
        tree = run.call("tree")
        x, y = center(node(tree, "increment"))
        args = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        canceled = self.client.reserve()
        self.assertEqual(self.client.manage("cancel", ticket=canceled)["state"], "canceled")
        with self.assertRaisesRegex(EngineError, "canceled"):
            run.call("touch", args, canceled)
        self.assertEqual(node(run.call("tree"), "count")["label"], "0")
        ticket = self.client.reserve()
        # Close the reply channel after dispatch without parsing the receipt.
        request = dict(v=2, id="lost", auth=self.client.auth, cmd="touch", ticket=ticket,
                       args=args, **run.target)
        run.proc.stdin.write(json.dumps(request).encode() + b"\n")
        run.proc.stdin.flush()
        run.disconnect()
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "complete")
        self.assertEqual(run.call("touch", args, ticket)["state"], "complete")
        self.assertEqual(node(run.call("tree"), "count")["label"], "1")
        with self.assertRaisesRegex(EngineError, "conflict"):
            run.call("touch", dict(args, x=x+10), ticket)
        self.assertTrue(run.tap("inert")["dispatched"])
        self.assertEqual(node(run.call("tree"), "count")["label"], "1")

    def test_read_only_grant_and_stale_generation(self):
        run = self.launch().ready()
        self.assertIs(run.call("hello")["can_drive"], True)
        grant = run.manage("grant", args={"role":"observer"})
        viewer = Run(Client(CLI, grant["auth"]), run.target, self.root)
        try:
            self.assertIs(viewer.call("hello")["can_drive"], False)
            self.assertEqual(node(viewer.call("tree"), "count")["label"], "0")
            for cmd in ["stop", "renew", "dispose"]:
                with self.assertRaisesRegex(EngineError, "denied"):
                    viewer.manage(cmd)
            with self.assertRaisesRegex(EngineError, "denied"):
                viewer.tap("increment")
            with self.assertRaisesRegex(EngineError, "denied"):
                run.manage("dispose")
            stale = dict(run.target, generation=secrets.token_hex(16))
            with self.assertRaisesRegex(EngineError, "stale_generation"):
                self.client.manage("stop", stale)
        finally:
            viewer.disconnect()
        self.assertEqual(run.manage("status")["health"], "interactive")

    def test_identical_ui_in_a_new_generation_requires_a_full_tree(self):
        first = self.launch("swift-uikit").ready()
        snapshot = first.call("tree")
        old = first.target
        driver = Run(Client(CLI, first.manage("grant", args={"role": "driver"})["auth"]),
                     old, self.root)
        try:
            self.assertIs(driver.call("hello")["can_drive"], True)
            with self.assertRaisesRegex(EngineError, "denied"):
                driver.manage("stop")
            with self.assertRaisesRegex(EngineError, "expired"):
                driver.tap("increment", self.client.reserve())
            self.assertTrue(driver.tap("increment")["dispatched"])
            self.assertEqual(node(first.call("tree"), "count")["label"], "1")
            first.manage("stop")
            self.client.wait(old, lambda s: s["stage"] == "exited")
            until(first.observer.gone)
            args = self.inspect("swift-uikit")
            del args["name"]
            target = first.manage("relaunch", args=args, ticket=self.client.reserve())
            self.runs.remove(first)
            second = self.track(target).ready()
            fresh = second.call("tree", {"since": snapshot["revision"]})
            self.assertNotIn("unchanged", fresh)
            self.assertNotEqual(fresh["revision"], snapshot["revision"])
            self.assertEqual(node(fresh, "count")["label"], "0")
            with self.assertRaisesRegex(EngineError, "stale_generation"):
                driver.call("tree")
            with self.assertRaisesRegex(EngineError, "denied"):
                driver.client.manage("status", second.target)
        finally:
            driver.disconnect()
            first.disconnect()

    def test_blocked_ui_forced_stop(self):
        run = self.launch("ignore-stop").ready()
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "outcome_unknown"):
            run.tap("stall", ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "unknown")
        self.client.wait(run.target, lambda s: s["health"] == "stalled", limit=6)
        run.manage("stop")
        final = self.client.wait(run.target, lambda s: s["stage"] == "exited", limit=5.5)
        self.assertTrue(final["exit"]["forced"])
        self.assertEqual(final["exit"]["signal"], 9)
        self.assertEqual(final["exit_kind"], "forced")
        self.assertEqual(final["exit"]["observation"],
                         {"exec_observed": True, "termination_requested": True})

    def test_signal_does_not_imply_force_or_a_kernel_cause(self):
        run = self.launch("signal-on-start")
        final = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        self.assertIsNone(final["interactive_ms"])
        self.assertEqual(final["exit_kind"], "signaled")
        self.assertEqual(final["exit"], {
            "code": None, "signal": 9, "forced": False,
            "observation": {"exec_observed": True, "termination_requested": False},
        })
        self.assertEqual(final["cleanup"], "complete")
        until(run.observer.gone)

    def test_app_exits_before_readiness_and_during_input(self):
        early = self.launch("exit-on-start")
        failed = self.client.wait(early.target, lambda s: s["stage"] == "exited")
        self.assertEqual(failed["exit"]["code"], 23)
        self.assertIsNone(failed["interactive_ms"])
        self.assertEqual(failed["last_stage"], "starting")
        self.assertEqual(failed["exit_kind"], "nonzero")
        app = self.launch("exit-on-tap").ready()
        hello = app.call("hello")
        with self.assertRaisesRegex(EngineError, "outcome_unknown"):
            app.tap("increment")
        failed = self.client.wait(app.target, lambda s: s["stage"] == "exited")
        self.assertEqual(failed["exit"]["code"], 24)
        self.assertEqual(failed["last_stage"], "running")
        self.assertEqual(failed["fidelity"], hello["fidelity"])
        times = [failed[name + "_ms"] for name in
                 ("started", "spawned", "channel", "interactive", "stopping", "confirmed")]
        self.assertEqual(times, sorted(times))

    def test_supervisor_and_parent_death(self):
        sibling = self.launch().ready()
        for role in ("supervisor", "parent"):
            with self.subTest(role=role):
                run = self.launch().ready()
                run.observer.signal(role, signal.SIGKILL)
                until(lambda: image(run.observer.record()["child"]["pid"]) is None)
                deadline = time.monotonic() + 10
                while True:
                    try:
                        with ThreadPoolExecutor(max_workers=2) as pool:
                            replies = list(pool.map(run.manage, ["reconcile"] * 2))
                        if all(s["stage"] == "exited" for s in replies):
                            break
                    except EngineError as error:
                        self.assertEqual(str(error), "busy")
                    if time.monotonic() > deadline:
                        self.fail("reconciliation failed")
                self.assertEqual(node(sibling.call("tree"), "count")["label"], "0")

    def test_capture_reader_that_stops_draining_is_bounded(self):
        run = self.launch().ready()
        with self.client.process("control") as proc:
            exchange(proc, 2, self.client.auth, "hello", run.target)
            # More PNG data than a pipe can hold, without consuming any reply.
            for index in range(16):
                request = dict(v=2, id=str(index), cmd="shot", auth=self.client.auth, **run.target)
                proc.stdin.write(json.dumps(request).encode() + b"\n")
            proc.stdin.flush()
            try:
                self.assertEqual(node(run.call("tree"), "count")["label"], "0")
                self.assertEqual(proc.wait(timeout=6), 4)
            finally:
                if proc.poll() is None:
                    proc.kill()
        self.assertTrue(run.manage("stop")["accepted"])
        self.client.wait(run.target, lambda s: s["stage"] == "exited", limit=5)

    def test_management_under_saturation(self):
        run = self.launch().ready()
        peers = []
        try:
            before = os.getcwd()
            os.chdir(self.root)
            try:
                for _ in range(8):
                    sock = socket.socket(socket.AF_UNIX)
                    peers.append(sock)
                    sock.connect(run.target["generation"] + ".live.sock")
                    sock.sendall(b"{")
            finally:
                os.chdir(before)
            self.assertEqual(run.manage("status")["health"], "interactive")
            start = time.monotonic()
            self.assertTrue(run.manage("stop")["accepted"])
            self.assertLess(time.monotonic() - start, 2)
            self.client.wait(run.target, lambda s: s["stage"] == "exited", limit=5)
        finally:
            for sock in peers:
                sock.close()

    def test_stop_with_exclusive_database_writer(self):
        run = self.launch().ready()
        child = run.observer.record()["child"]["pid"]
        observer = Client(CLI, run.manage("grant", args={"role": "observer"})["auth"])
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            db.execute("BEGIN EXCLUSIVE")
            try:
                with self.assertRaisesRegex(EngineError, "denied"):
                    observer.manage("stop", run.target)
                self.assertIsNotNone(image(child))
                self.assertTrue(run.manage("stop")["accepted"])
                until(lambda: image(child) is None, timeout=5.5)
            finally:
                db.rollback()

    def test_suspended_app_loses_parent(self):
        run = self.launch().ready()
        run.observer.signal("child", signal.SIGSTOP)
        try:
            run.observer.signal("parent", signal.SIGKILL)
            until(lambda: image(run.observer.record()["child"]["pid"]) is None, timeout=5)
            state = self.client.wait(run.target, lambda s: s["stage"] == "exited")
            self.assertEqual(state["reason"], "parent_lost")
        finally:
            if image(run.observer.record()["child"]["pid"]) is not None:
                run.observer.signal("child", signal.SIGCONT)

    def test_readiness_and_rotation(self):
        run = self.launch("delayed")
        self.client.wait(run.target, lambda s: s["health"] == "no_surface")
        run.ready()
        tree = run.call("tree")
        self.assertIs(tree["partial"], False)
        cached = run.call("tree", {"since": tree["revision"]})
        self.assertIs(cached["unchanged"], True)
        self.assertEqual(cached["revision"], tree["revision"])
        self.assertEqual(snapshot(tree), snapshot(run.call("tree")))
        run.call("rotate", {"orientation":"landscape"}, self.client.reserve())
        until(lambda: run.call("geometry")["geometry"]["revision"] != tree["geometry"]["revision"])
        with self.assertRaisesRegex(EngineError, "stale_geometry"):
            run.call("touch", dict(x=100, y=200, revision=tree["geometry"]["revision"]), self.client.reserve())
        self.assertNotIn("unchanged", run.call("tree", {"since":tree["revision"]}))

    def test_stream_reconnect(self):
        run = self.launch().ready()
        for _ in range(2):
            with self.client.process("control") as proc:
                exchange(proc, 2, self.client.auth, "hello", run.target)
                header = exchange(proc, 2, self.client.auth, "stream", run.target)
                self.assertEqual(header["format"], "annexb")
                size, key, _ = __import__("struct").unpack("<IBd", proc.stdout.read(13))
                self.assertEqual(key, 1)
                self.assertTrue(proc.stdout.read(size).startswith(b"\0\0\0\1"))
                self.assertTrue(run.call("tree")["nodes"])
                proc.kill()


if __name__ == "__main__":
    unittest.main(verbosity=2)
