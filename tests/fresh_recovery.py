"""Recover interrupted launches through JSON. Preparation requires debug test hooks."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest

import faults
from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until


def inventory(bundle):
    """Independently preserve identity, permissions and content across a rename."""
    result = {}
    for entry in (bundle, *bundle.rglob("*")):
        info = entry.lstat()
        if stat.S_ISREG(info.st_mode):
            digest = hashlib.sha256(entry.read_bytes()).digest()
        elif stat.S_ISDIR(info.st_mode):
            digest = None
        else:
            raise AssertionError("unexpected entry in the disposable fixture")
        result[entry.relative_to(bundle)] = (info.st_dev, info.st_ino, info.st_mode, digest)
    return result


def observe(script, *args):
    # Only these independent observers inspect process identities and storage.
    # No credentials or registry contents pass back to a recovery client.
    subprocess.run([sys.executable, "-I", "-B", ROOT / "tests/paused" / script, *args],
                   stdin=subprocess.DEVNULL, check=True, timeout=18)


# The worker uses only the standalone client. No credential in argv, files or
# stdout. Its one line of output acknowledges a completed last renewal.
OWNER = """
import json, os, sys
os.setpgrp()
sys.path.insert(0, sys.argv[1])
from counter import Client

request = json.loads(sys.stdin.readline())
owner = Client(sys.argv[2], request["auth"])
path = request["path"]
build = owner.manage("inspect", args={"path": path})["build"]
target = owner.manage("launch", args=dict(path=path, build=build, name="leased", offline=True),
                      ticket=request["ticket"])
initial = owner.manage("status", target)
if initial["expires_ms"] != initial["started_ms"] + 30000:
    raise RuntimeError("unexpected initial lease")
ready = owner.wait(target, lambda status: status["health"] == "interactive", limit=120)
lease = owner.manage("renew", target, ticket=owner.reserve())
if lease["expires_ms"] <= ready["expires_ms"]:
    raise RuntimeError("owner did not extend its lease")
print(lease["expires_ms"], flush=True)
sys.stdin.readline()
"""


class FreshRecovery(EngineCase):
    pause = faults.Faults.pause

    def managed(self, client, target):
        run = Run(client, target, self.root)
        self.runs.append(run)
        return run

    def reconnect(self, original, ticket):
        # The new client discovers the attempt only from the saved authority
        # and the launch ticket. The previous handle is just an assertion.
        fresh = Client(CLI, original.client.auth)
        receipt = fresh.manage("operation", ticket=ticket)
        self.assertEqual(receipt["state"], "complete")
        recovered = Run(fresh, receipt, self.root)
        self.assertEqual(recovered.target, original.target)
        self.runs[self.runs.index(original)] = recovered
        return recovered

    @contextmanager
    def viewer(self, run):
        grant = run.manage("grant", args={"role": "observer"})
        reader = Run(Client(CLI, grant["auth"]), run.target, self.root)
        try:
            yield reader
        finally:
            reader.disconnect()

    def increment(self, run):
        self.assertEqual(node(run.call("tree"), "count")["label"], "0")
        self.assertTrue(run.tap("increment")["dispatched"])
        self.assertEqual(node(run.call("tree"), "count")["label"], "1")

    def start_sibling(self):
        args = dict(self.inspect("swift-uikit"), offline=True)
        self.sibling = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve()))
        self.expiry = self.client.wait(self.sibling.target, lambda s: s["health"] == "interactive",
                                       limit=120)["expires_ms"]
        with self.viewer(self.sibling) as reader:
            self.assertEqual(node(reader.call("tree"), "count")["label"], "0")
        # Disconnecting an observer must leave its owner's control usable.
        self.increment(self.sibling)
        self.renew_at = time.monotonic() + 7

    def maintain_sibling(self, verify=False):
        if time.monotonic() >= self.renew_at:
            lease = self.sibling.manage("renew", ticket=self.client.reserve())
            self.assertGreater(lease["expires_ms"], self.expiry)
            self.expiry = lease["expires_ms"]
            self.renew_at = time.monotonic() + 7
            verify = True
        if verify:
            self.assertEqual(node(self.sibling.call("tree"), "count")["label"], "1")
            self.assertEqual(self.sibling.manage("status")["health"], "interactive")

    def reconcile(self, run):
        def closed():
            self.maintain_sibling()
            try:
                status = run.manage("reconcile")
            except EngineError as error:
                self.assertIn(str(error), ("busy", "cleanup_blocked"))
                return False
            return status["stage"] == "exited" and status["cleanup"] == "complete"

        until(closed, timeout=8)
        status = run.manage("status")
        self.assertEqual(status["stage"], "exited")
        self.assertEqual(status["cleanup"], "complete")
        self.assertEqual(status["storage"], "retained")
        self.assertFalse(status.get("reconcile_required"))
        return status

    def dispose(self, run):
        run.cleanup()
        self.runs.remove(run)
        observe("disposal_observer.py", "verify", run.target["instance"], run.target["generation"])

    def test_interrupted_preparation_at_the_same_source_path(self):
        self.start_sibling()
        inert, active = self.inspect("inert"), self.inspect("swift-uikit")
        self.assertNotEqual(inert["build"], active["build"])
        for point, reason in (("copying", "supervisor_lost"), ("signing", "parent_lost"),
                              ("copying", "build_changed")):
            with self.subTest(point=point, reason=reason), tempfile.TemporaryDirectory(
                    dir=self.root.parent) as work:
                source = Path(work) / "Counter.app"
                previous = Path(work) / "previous.app"
                replacement = Path(work) / "next.app"
                shutil.copytree(inert["path"], source)
                shutil.copytree(active["path"], replacement)
                before, after = inventory(source), inventory(replacement)

                def swap():
                    source.rename(previous)
                    replacement.rename(source)

                self.maintain_sibling(verify=True)
                owner = Client(CLI)
                inspection = owner.manage("inspect", args={"path": str(source)})
                self.assertEqual(inspection["build"], inert["build"])
                args = dict(path=str(source), build=inspection["build"], name="interrupted", offline=True)
                ticket = owner.reserve()
                with self.pause(point) as reached:
                    run = self.managed(owner, owner.manage("launch", args=args, ticket=ticket))
                    reached()
                    self.assertEqual(run.manage("status")["stage"], "preparing")
                    self.maintain_sibling(verify=True)
                    schedule = (self.root, run.target["instance"], run.target["generation"], point)
                    if reason == "build_changed":
                        observe("observer.py", *schedule, "check-copy")
                        swap()
                    else:
                        observe("observer.py", *schedule, "interrupt")

                run = self.reconnect(run, ticket)
                closed = self.reconcile(run)
                self.assertEqual(closed["build"], inert["build"])
                self.assertEqual(closed["reason"], reason)
                self.assertEqual(closed["last_stage"], "preparing")
                self.assertIsNone(closed["spawned_ms"])
                self.assertIsNone(closed["interactive_ms"])
                observe("observer.py", *schedule, "check-exit")
                if reason != "build_changed":
                    swap()
                self.assertEqual(inventory(previous), before)
                self.assertEqual(inventory(source), after)
                fresh = run.client
                changed = fresh.manage("inspect", args={"path": str(source)})
                self.assertEqual(changed["bundle"], inspection["bundle"])
                self.assertEqual(changed["build"], active["build"])
                repeated = fresh.manage("launch", args=args, ticket=ticket)
                self.assertEqual({k: repeated[k] for k in run.target}, run.target)
                stale = fresh.reserve()
                new = dict(path=str(source), build=changed["build"], offline=True)
                with self.assertRaisesRegex(EngineError, "^build_changed$"):
                    run.manage("relaunch", args=new, ticket=stale)
                self.assertEqual(fresh.manage("cancel", ticket=stale)["state"], "canceled")

                # Leave the interrupted storage in place until the replacement
                # performs an action the original inert build could not.
                retry = self.managed(fresh, fresh.manage("launch", args=dict(new, name="replacement"),
                                                         ticket=fresh.reserve()))
                for key in run.target:
                    self.assertNotEqual(run.target[key], retry.target[key])

                def ready(status):
                    self.maintain_sibling()
                    return status["health"] == "interactive"

                self.assertEqual(fresh.wait(retry.target, ready, limit=120)["build"], active["build"])
                self.assertEqual(retry.call("hello")["build"], active["build"])
                self.increment(retry)
                self.dispose(run)
                self.assertEqual(node(retry.call("tree"), "count")["label"], "1")
                self.dispose(retry)
                self.assertEqual(inventory(previous), before)
                self.assertEqual(inventory(source), after)
                self.maintain_sibling(verify=True)

    @contextmanager
    def lease_owner(self, authority, ticket):
        request = dict(auth=authority.auth, ticket=ticket,
                       path=str(ROOT / "build/fixtures/swift-uikit/Counter.app"))
        run = None
        with subprocess.Popen([sys.executable, "-I", "-B", "-c", OWNER, ROOT / "examples", CLI],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as worker:
            try:
                worker.stdin.write(json.dumps(request) + "\n")
                worker.stdin.flush()
                deadline = time.monotonic() + 120
                while not select.select([worker.stdout], [], [], .15)[0]:
                    self.maintain_sibling()
                    self.assertIsNone(worker.poll())
                    self.assertLess(time.monotonic(), deadline, "owner startup timed out")
                expiry = int(worker.stdout.readline())
                run = self.managed(authority, authority.manage("operation", ticket=ticket))
                yield worker, run, expiry
            finally:
                if worker.poll() is None:
                    # Only an early failure can leave a request bridge active.
                    # The supervisor has a separate process group.
                    try:
                        if os.getpgid(worker.pid) == worker.pid:
                            os.killpg(worker.pid, signal.SIGKILL)
                        else:
                            worker.kill()
                    except ProcessLookupError:
                        pass
                worker.wait(timeout=5)
                if run is None:
                    receipt = authority.manage("operation", ticket=ticket)
                    if not receipt.get("instance"):
                        receipt = authority.manage("cancel", ticket=ticket)
                    if receipt.get("instance"):
                        self.managed(authority, receipt)

    def test_real_owner_loss_after_readiness_with_connected_observer(self):
        self.start_sibling()
        initial_expiry = self.expiry
        authority = Client(CLI)
        ticket = authority.reserve()
        with self.lease_owner(authority, ticket) as (worker, run, expiry), self.viewer(run) as reader:
            before = reader.manage("status")
            self.assertEqual((before["stage"], before["health"]), ("running", "interactive"))
            self.assertIsNotNone(before["interactive_ms"])
            self.assertEqual(before["expires_ms"], expiry)
            denied = reader.client.reserve()
            with self.assertRaisesRegex(EngineError, "^denied$"):
                reader.manage("renew", ticket=denied)
            self.assertEqual(reader.client.manage("cancel", ticket=denied)["state"], "canceled")
            self.assertFalse(reader.call("hello")["can_drive"])
            self.assertEqual(node(reader.call("tree"), "count")["label"], "0")
            connection = reader.proc
            self.assertIsNone(worker.poll())
            worker.kill()
            self.assertEqual(worker.wait(timeout=5), -signal.SIGKILL)
            lost = time.monotonic()
            run = self.reconnect(run, ticket)

            # No wait helper here. Only the sibling may receive renewals.
            samples = 0
            while True:
                self.maintain_sibling()
                status = reader.manage("status")
                elapsed = time.monotonic() - lost
                self.assertLess(elapsed, 38, "orphaned run did not expire")
                self.assertEqual(status["expires_ms"], expiry)
                self.assertEqual(status["interactive_ms"], before["interactive_ms"])
                self.assertFalse(status.get("reconcile_required"))
                self.assertIs(reader.proc, connection)
                self.assertIsNone(connection.poll())
                if status["stage"] == "exited":
                    break
                if elapsed < 24:
                    self.assertEqual(node(reader.call("tree"), "count")["label"], "0")
                    samples += 1
                time.sleep(.35)
            self.assertGreater(samples, 10)
            self.assertEqual(status["reason"], "owner_expired")
            self.assertEqual(status["last_stage"], "running")
            self.assertEqual(status["cleanup"], "complete")
            self.assertEqual(status["storage"], "retained")
            self.assertGreaterEqual(status["stopping_ms"], expiry)
            self.assertGreaterEqual(status["confirmed_ms"], expiry)
            self.assertLess(status["confirmed_ms"] - expiry, 6000)
            with self.assertRaisesRegex(EngineError, "^not_ready$"):
                reader.call("tree")
            with self.viewer(run) as another, self.assertRaisesRegex(EngineError, "^not_ready$"):
                another.call("hello")
            late = run.client.reserve()
            with self.assertRaisesRegex(EngineError, "^not_running$"):
                run.manage("renew", ticket=late)
            run.client.manage("cancel", ticket=late)
            observe("request_observer.py", "gone", run.target["instance"], run.target["generation"])
            self.assertEqual(self.reconcile(run)["confirmed_ms"], status["confirmed_ms"])
        self.dispose(run)
        self.assertGreater(self.expiry, initial_expiry)
        self.maintain_sibling(verify=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
