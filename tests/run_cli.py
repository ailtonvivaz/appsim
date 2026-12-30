"""Exercise the ephemeral app launcher, including an external viewer peer."""
from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

from lifecycle import CLI, ROOT, image, until


# The fake viewer does not have an owner credential. It checks real driver
# access via a separate bridge, then exits or waits for the CLI to close it.
VIEWER = """
import json, os, pathlib, re, signal, subprocess, sys

engine, = sys.argv[1:]
assert pathlib.Path(engine).is_absolute()
grant = json.loads(sys.stdin.readline())
assert not sys.stdin.read()
assert re.fullmatch("[a-f0-9]{64}", grant["auth"])
assert grant["auth"] not in repr(sys.argv) + repr(os.environ)
expected = grant.pop("build")
def call(mode, version, command):
    request = dict(v=version, id="check", cmd=command, **grant)
    requests = [request]
    if mode == "control" and command != "hello":
        # Negotiate on the same bridge as the read.
        requests.insert(0, dict(request, id="bind", cmd="hello"))
    result = subprocess.run([engine, mode], text=True, capture_output=True,
                            input="".join(json.dumps(req)+"\\n" for req in requests), timeout=10)
    replies = [json.loads(line) for line in result.stdout.splitlines()]
    assert [reply["id"] for reply in replies] == [req["id"] for req in requests]
    if len(requests) == 2:
        assert replies[0]["ok"]["build"] == expected
    return replies[-1]
hello = call("control", 2, "hello")["ok"]
assert hello["build"] == expected
assert hello["can_drive"] is True
capture = os.environ["FAKE_VIEWER_MODE"] == "announcements"
assert ("announcements" in hello["commands"]) == capture
if capture:
    assert hello["capture_announcements"] is True
    assert hello["fidelity"]["announcements"] == "partial"
    page = call("control", 2, "announcements")["ok"]
    assert page["partial"] is True and isinstance(page["entries"], list)
else:
    assert "capture_announcements" not in hello
    assert "announcements" not in hello["fidelity"]
assert call("request", 1, "stop")["error"] == "denied"
status = call("request", 1, "status")["ok"]
assert status["health"] == "interactive"
mode = os.environ["FAKE_VIEWER_MODE"]
if mode == "stubborn":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
pathlib.Path(os.environ["FAKE_VIEWER_PID"]).write_text(str(os.getpid()))
if mode in ("stubborn", "wait"):
    signal.pause()
sys.exit(4 if mode == "lost" else 0)
"""


class RunCommand(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="appsim-command-", dir=ROOT / "build")
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)
        self.state = self.path / "state"
        self.marker = self.path / "viewer-pid"
        self.viewer = self.path / "appsim-viewer"
        self.viewer.write_text(f"#!{sys.executable} -I\n" + VIEWER)
        self.viewer.chmod(0o700)
        self.env = dict(os.environ, APPSIM_RUST_ROOT=str(self.state),
                        FAKE_VIEWER_PID=str(self.marker), FAKE_VIEWER_MODE="close")

    def start(self, *args, mode="swift-uikit", engine=CLI):
        app = ROOT / "build" / "fixtures" / mode / "Counter.app"
        return subprocess.Popen([engine, "run", app, *args], env=self.env, cwd=self.path,
                                text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def check(self, process, expected=0, timeout=24):
        try:
            stdout, stderr = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.communicate(timeout=16)
            raise
        self.assertEqual(process.returncode, expected, stderr)
        self.assertEqual(stdout, "")
        self.assertNotRegex(stderr, "[a-f0-9]{32}")
        self.assertNotIn(str(self.path), stderr)
        self.assertNotIn(str(ROOT), stderr)
        return stderr

    def verify_closed(self):
        # Only the test observer checks the private inventory.
        uri = (self.state / "registry.sqlite").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True)) as db:
            record, = [json.loads(row[0]) for row in db.execute("SELECT record FROM instances")]
        self.assertEqual(record["stage"], "exited")
        self.assertEqual(record["cleanup"], "complete")
        self.assertEqual(record["storage"], "disposed")
        self.assertFalse(any((self.state / "instances").iterdir()))
        self.assertFalse(any((self.state / "trash").iterdir()))
        self.assertFalse(list(self.state.glob("*.sock")))
        self.assertFalse(list(self.state.glob("*.peer")))
        for role in ("supervisor", "parent", "child"):
            if record[role]:
                until(lambda: image(record[role]["pid"]) is None)
        if self.marker.exists():
            self.assertIsNone(image(int(self.marker.read_text())))
        return record

    def test_invalid_flags_and_missing_viewer_create_no_instance(self):
        for args in [("--duration", "0"), ("--duration", "x"), ("--name", "--offline"),
                     ("--name", "bad name"), ("--profile", "unknown"), ("--viewer", "relative"),
                     ("--no-viewer", "--viewer", self.viewer), ("--no-viewer", "--no-viewer"),
                     ("--offline", "--offline"), ("--allow-loopback", "8081"),
                     ("--offline", "--allow-loopback"),
                     ("--offline", "--allow-loopback", "8081", "--allow-loopback", "8082")]:
            with self.subTest(args=args):
                self.check(self.start(*args), 2)
        for port in ("0", "65536", "-1", "+80", "80.0", "http", "127.0.0.1:80", " 80", ""):
            with self.subTest(port=port):
                self.check(self.start("--offline", "--allow-loopback", port), 2)
        self.check(self.start("--viewer", self.path / "missing"), 5)
        self.assertFalse(self.state.exists())

    def test_offline_loopback_reaches_the_engine(self):
        self.check(self.start("--allow-loopback", "65535", "--offline", "--no-viewer",
                              "--duration", "1"))
        record = self.verify_closed()
        self.assertTrue(record["offline"])
        self.assertEqual(record["loopback_port"], 65535)

    def test_headless_duration_starts_when_ready(self):
        output = self.check(self.start("--no-viewer", "--name", "ephemeral", "--duration", "1",
                                       "--offline", "--profile", "iphone-15-pro", mode="delayed"))
        self.assertIn("appsim ready", output)
        self.assertFalse(self.marker.exists())
        record = self.verify_closed()
        self.assertTrue(record["offline"])
        self.assertIsNone(record.get("loopback_port"))
        self.assertEqual(record["profile"], "iphone-15-pro")
        evidence = record["evidence"]
        self.assertGreaterEqual(evidence["stopping_ms"] - evidence["interactive_ms"], 1000)

    def test_packaged_viewer_receives_only_driver_access(self):
        engine = self.path / "appsim"
        shutil.copy2(CLI, engine)
        output = self.check(self.start(engine=engine))
        self.assertIn("stopped and disposed", output)
        self.assertTrue(self.marker.exists())
        self.verify_closed()

    def test_viewer_can_read_announcements_only_when_requested(self):
        self.env["FAKE_VIEWER_MODE"] = "announcements"
        self.check(self.start("--viewer", self.viewer, "--offline", "--capture-announcements"))
        self.assertTrue(self.marker.exists())
        self.assertIs(self.verify_closed()["capture_announcements"], True)

    def test_lost_viewer_does_not_abandon_instance(self):
        self.env["FAKE_VIEWER_MODE"] = "lost"
        output = self.check(self.start("--viewer", self.viewer), 4)
        self.assertIn("disconnected", output)
        self.assertTrue(self.marker.exists())
        self.verify_closed()

    def test_duration_closes_viewer(self):
        self.env["FAKE_VIEWER_MODE"] = "wait"
        self.check(self.start("--viewer", self.viewer, "--duration", "2",
                              "--offline", "--allow-loopback", "1"))
        self.assertTrue(self.marker.exists())
        self.assertEqual(self.verify_closed()["loopback_port"], 1)

    def test_interrupt_reaps_unresponsive_viewer(self):
        self.env["FAKE_VIEWER_MODE"] = "stubborn"
        with self.start("--viewer", self.viewer, "--duration", "30") as process:
            try:
                until(lambda: self.marker.is_file() or process.poll() is not None, timeout=15)
            finally:
                if process.poll() is None:
                    process.send_signal(signal.SIGINT)
                self.check(process, 130, timeout=12)
        self.assertTrue(self.marker.exists())
        self.verify_closed()

    def test_termination_during_launch(self):
        with self.start("--no-viewer", mode="no-surface") as process:
            try:
                until(lambda: any(self.state.glob("*.live.sock")), timeout=12)
            finally:
                process.terminate()
                self.check(process, 143, timeout=14)
        self.verify_closed()

    def test_exit_before_readiness_reports_diagnostics(self):
        output = self.check(self.start("--no-viewer", mode="exit-on-start"), 5)
        self.assertNotIn("appsim ready", output)
        self.assertIn("stage=starting", output)
        self.assertIn("reason=app_exit", output)
        self.assertIn("exit_kind=nonzero", output)
        self.verify_closed()

    def registry_when_running(self):
        until(lambda: any(self.state.glob("*.live.sock")), timeout=12)
        db = sqlite3.connect(self.state / "registry.sqlite", isolation_level=None)
        self.addCleanup(db.close)

        def record():
            row, = db.execute("SELECT record FROM instances")
            return json.loads(row[0])

        until(lambda: record()["health"] == "interactive", timeout=12)
        return db, record

    def test_status_survives_brief_exclusive_lock(self):
        with self.start("--no-viewer", "--duration", "3") as process:
            db, _ = self.registry_when_running()
            with db:
                db.execute("BEGIN EXCLUSIVE")
                # Cover a full status interval plus SQLite's busy budget.
                time.sleep(1.3)
            self.assertIn("appsim ready", self.check(process))
        self.assertEqual(self.verify_closed()["reason"], "requested")

    def test_first_renewal_survives_a_competing_writer(self):
        with self.start("--no-viewer") as process:
            try:
                db, record = self.registry_when_running()
                original = record()
                self.assertEqual(original["expires_ms"] - original["started_ms"], 30_000)

                def renewal_receipts():
                    rows = db.execute(
                        "SELECT response FROM operations WHERE target=? AND generation=? "
                        "AND state='complete' AND id<>?",
                        (original["instance"], original["generation"], original["operation"]),
                    )
                    values = (json.loads(row[0])["value"] for row in rows)
                    return [v["expires_ms"] for v in values if set(v) == {"expires_ms"}]

                def elapsed_ms():
                    now = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW) // 1_000_000
                    return now - original["started_ms"]

                # Cover the first 8 s renewal and SQLite's 300 ms busy budget.
                time.sleep(max(0, 7000 - elapsed_ms()) / 1000)
                with db:
                    db.execute("BEGIN IMMEDIATE")
                    self.assertLess(elapsed_ms(), 8000, "writer missed the first renewal window")
                    self.assertEqual(record()["expires_ms"], original["expires_ms"])
                    self.assertEqual(db.execute("SELECT count(*) FROM operations").fetchone(), (1,))
                    time.sleep(2)
                    self.assertEqual(record()["expires_ms"], original["expires_ms"])
                    self.assertEqual(renewal_receipts(), [])
                    blocked_until = elapsed_ms()
                # An expiry write precedes the parent's acknowledgement. Wait
                # for the correlated receipt while this generation is live.
                until(lambda: process.poll() is not None or renewal_receipts(), timeout=3)
                renewed = record()
                receipts = renewal_receipts()
                self.assertIsNone(process.poll())
            finally:
                # --duration starts at UI readiness, but the renewal schedule
                # starts at launch. A slow UI could allow a second renewal.
                process.terminate()
                self.assertIn("stopped and disposed", self.check(process, 143, timeout=14))
        self.assertEqual(renewed["stage"], "running")
        renewal_ms = renewed["expires_ms"] - original["expires_ms"]
        self.assertGreaterEqual(blocked_until, 9000)
        self.assertGreaterEqual(renewal_ms, blocked_until)
        self.assertLess(renewal_ms, 16_000)
        self.assertEqual(receipts, [renewed["expires_ms"]])
        self.assertEqual(renewal_receipts(), receipts)
        self.assertEqual(self.verify_closed()["reason"], "requested")

    def test_interrupted_cleanup_survives_a_competing_writer(self):
        with self.start("--no-viewer", "--duration", "15") as process:
            db, record = self.registry_when_running()
            process.terminate()
            deadline = time.monotonic() + 10
            while record()["stage"] != "exited":
                self.assertLess(time.monotonic(), deadline)
                time.sleep(.001)
            with db:
                db.execute("BEGIN IMMEDIATE")
                self.assertEqual(record()["storage"], "retained")
                # The disposal credential is distinct from the launch owner.
                # Verify contention began before its first reservation.
                other = db.execute("SELECT count(*) FROM operations WHERE caller <> "
                                   "(SELECT caller FROM operations WHERE id=?)",
                                   (record()["operation"],)).fetchone()
                self.assertEqual(other, (0,))
                time.sleep(.8)
            self.check(process, 143, timeout=14)
        self.verify_closed()

    def test_duration_survives_first_lease(self):
        self.check(self.start("--no-viewer", "--duration", "32"), timeout=56)
        record = self.verify_closed()
        self.assertEqual(record["reason"], "requested")
        self.assertGreater(record["expires_ms"], record["started_ms"] + 30_000)


if __name__ == "__main__":
    unittest.main(verbosity=2)
