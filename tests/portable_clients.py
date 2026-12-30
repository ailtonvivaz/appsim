"""Verify disposal ordering with precompiled clients and one local fixture."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from lifecycle import CLI, ROOT
from packaged import verify_cleanup


# Relay real requests verbatim. Hold the fixture's lifetime lock for exactly
# the first reconciliation or disposal after a terminal status. The engine
# itself must report the contention. Record only the observed ordering.
BRIDGE = r"""
import fcntl, json, os, pathlib, signal, subprocess, sys

engine = os.environ["TEST_ENGINE"]
if sys.argv[1] != "request":
    os.execv(engine, [engine, *sys.argv[1:]])
root = pathlib.Path(__file__).parent
terminal, held = root / "terminal", root / "held"
data = sys.stdin.buffer.readline()
cmd = json.loads(data)["cmd"]

def forward():
    return subprocess.run([engine, "request"], input=data, capture_output=True, timeout=30)

if terminal.exists() and not held.exists() and cmd in ("reconcile", "dispose"):
    owner, = (root / "state" / "locks").glob("*.owner")
    signal.alarm(10)
    with owner.open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        reply = forward()
    signal.alarm(0)
else:
    reply = forward()

state = json.loads(reply.stdout).get("ok", {})
if cmd == "status" and state.get("stage") == "exited" and state.get("cleanup") == "complete":
    terminal.touch()
if terminal.exists() and cmd in ("grant", "reserve", "dispose", "reconcile"):
    event = cmd
    if cmd == "reconcile" and state.get("stage") == "exited" and state.get("cleanup") == "complete":
        if state.get("held") is True and state.get("storage") == "retained":
            held.touch()
            event = "held"
        elif state.get("held", False) is False and state.get("storage") in ("retained", "disposed"):
            event = state["storage"]
    with (root / "trace").open("a") as trace:
        print(event, file=trace)
sys.stdout.buffer.write(reply.stdout)
sys.exit(reply.returncode)
"""


PYTHON = """
import runpy, sys
source, bridge, app = sys.argv[1:]
client = runpy.run_path(source)["Client"](bridge)
build = client.manage("inspect", args={"path": app})["build"]
target = client.manage("launch", args=dict(path=app, build=build, name="offline", offline=True),
                       ticket=client.reserve())
try:
    client.wait(target, lambda s: s["health"] == "interactive", limit=120)
finally:
    client.close(target)
"""


class PortableClients(unittest.TestCase):
    def exercise(self, command):
        app = ROOT / "build/fixtures/swift-uikit/Counter.app"
        with tempfile.TemporaryDirectory(prefix="appsim-client-", dir=ROOT / "build") as directory:
            root = Path(directory)
            bridge = root / "appsim"
            bridge.write_text(f"#!{sys.executable} -I\n" + BRIDGE)
            bridge.chmod(0o700)
            env = dict(HOME=directory, TMPDIR=directory + "/", PATH="/usr/bin:/bin",
                       TEST_ENGINE=str(CLI), APPSIM_RUST_ROOT=str(root / "state"))
            try:
                result = subprocess.run([*command, bridge, app], cwd=root, env=env, capture_output=True,
                                        timeout=165)
            except subprocess.TimeoutExpired:
                raise AssertionError("counter client missed its deadline") from None
            trace = root / "trace"
            events = trace.read_text().splitlines() if trace.exists() else []
            self.assertEqual(events, ["held", "retained", "grant", "reserve", "dispose",
                                      "disposed", "disposed"])
            self.assertEqual(result.returncode, 0)
            self.assertEqual(len(result.stderr), 0)
            verify_cleanup(root / "state", 1)

    def test_rust_waits_for_release(self):
        self.exercise([os.environ.get("APPSIM_RUST_COUNTER", ROOT / "target/release/examples/counter")])

    def test_swift_waits_for_release(self):
        self.exercise([os.environ.get("APPSIM_SWIFT_COUNTER", ROOT / "build/portable-swift-counter")])

    def test_python_waits_for_release(self):
        self.exercise([sys.executable, "-I", "-B", "-c", PYTHON, ROOT / "examples/counter.py"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
