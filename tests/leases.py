"""Real lease and heartbeat tests. Run separately from the fast checks."""
import json
import os
import select
import signal
import subprocess
import sys
import time
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, image, node, until


class Leases(EngineCase):
    def test_owner_dies_during_launch_with_observer_connected(self):
        sibling = self.launch("swift-uikit").ready()
        self.assertTrue(sibling.tap("increment")["dispatched"])
        renew_sibling_at = time.monotonic() + 5

        def maintain_sibling():
            nonlocal renew_sibling_at
            if time.monotonic() >= renew_sibling_at:
                sibling.manage("renew", ticket=self.client.reserve())
                self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
                renew_sibling_at = time.monotonic() + 7

        def evidence(status):
            return {key: status.get(key) for key in (
                "stage", "health", "last_stage", "reason", "exit_kind", "reconcile_required",
                "started_ms", "spawned_ms", "channel_ms", "last_probe_ms", "interactive_ms",
                "progress_ms", "expires_ms", "stopping_ms", "confirmed_ms", "cleanup",
            )}

        # A separate client holds the lease. The coordinator retains only the
        # information needed to verify recovery and dispose of the test data.
        worker = """
import json, os, select, sys
os.setpgrp()
sys.path.insert(0,sys.argv[1])
from counter import Client
request = json.loads(sys.stdin.readline())
owner = Client(sys.argv[2], request["auth"])
target = owner.manage("launch", args=request["args"], ticket=request["ticket"])
print(json.dumps(target), flush=True)
while not select.select([sys.stdin], [], [], 8)[0]:
    owner.manage("renew", target, ticket=owner.reserve())
# Acknowledge only after both request processes have exited. Wait for SIGKILL.
if sys.stdin.readline():
    print("idle", flush=True)
    sys.stdin.readline()
"""
        with subprocess.Popen([sys.executable, "-I", "-B", "-c", worker, ROOT / "examples", CLI],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as owner:
            def worker_line(deadline, phase):
                while True:
                    left = deadline - time.monotonic()
                    self.assertGreater(left, 0, f"owner timed out during {phase}")
                    if select.select([owner.stdout], [], [], min(left, .15))[0]:
                        line = owner.stdout.readline()
                        self.assertTrue(line, f"owner exited during {phase}")
                        return line
                    maintain_sibling()

            try:
                ticket = self.client.reserve()
                request = dict(auth=self.client.auth, args=self.inspect("no-surface"), ticket=ticket)
                owner.stdin.write(json.dumps(request) + "\n")
                owner.stdin.flush()
                run = self.track(json.loads(worker_line(time.monotonic() + 10, "launch")))
                role = run.manage("grant", args={"role": "observer"})
                observer = Client(CLI, role["auth"])
                # Client.wait would attempt a renewal. The observer only reads.
                deadline = time.monotonic() + 10
                while True:
                    maintain_sibling()
                    status = observer.manage("status", run.target)
                    detail = evidence(status)
                    self.assertIsNone(owner.poll(), detail)
                    self.assertFalse(status.get("reconcile_required"), detail)
                    self.assertNotIn(status["stage"], ("stopping", "exited"), detail)
                    self.assertIsNone(status["interactive_ms"], detail)
                    self.assertLess(time.monotonic(), deadline, detail)
                    if status["health"] == "no_surface":
                        self.assertEqual(status["stage"], "starting", detail)
                        break
                    time.sleep(.15)
                owner.stdin.write("pause\n")
                owner.stdin.flush()
                self.assertEqual(worker_line(deadline, "renewal barrier"), "idle\n")
                self.assertIsNone(owner.poll())
            finally:
                if owner.poll() is None:
                    # The engine supervisor has its own group. On early failures
                    # include any short-lived request still held by this worker.
                    try:
                        if os.getpgid(owner.pid) == owner.pid:
                            os.killpg(owner.pid, signal.SIGKILL)
                        else:
                            owner.kill()
                    except ProcessLookupError:
                        pass  # The worker exited between poll and signal.
                owner.wait(timeout=5)
        self.assertEqual(owner.returncode, -signal.SIGKILL)
        expires = observer.manage("status", run.target)["expires_ms"]
        limit = time.monotonic() + 38
        while True:
            maintain_sibling()
            status = observer.manage("status", run.target)
            detail = evidence(status)
            self.assertLess(time.monotonic(), limit, detail)
            self.assertEqual(status["expires_ms"], expires, detail)
            self.assertIsNone(status["interactive_ms"], detail)
            if status["stage"] == "exited":
                break
            time.sleep(.15)
        self.assertEqual(status["reason"], "owner_expired", detail)
        self.assertGreaterEqual(status["confirmed_ms"], expires, detail)
        self.assertLess(status["confirmed_ms"] - expires, 6000, detail)
        self.assertEqual(status["cleanup"], "complete", detail)
        until(run.observer.gone)
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")

    def test_missing_surface_expires_despite_active_owner(self):
        run = self.launch("no-surface")
        self.client.wait(run.target, lambda s: s["health"] == "no_surface")
        # Keep renewing so the fixed launch budget is the only deadline due.
        deadline = time.monotonic() + 128
        renew = time.monotonic() + 8
        renewals = 0
        while time.monotonic() < deadline:
            status = run.manage("status")
            if status["stage"] == "exited":
                break
            if time.monotonic() >= renew and renewals < 14:
                run.manage("renew", ticket=self.client.reserve())
                renewals += 1
                renew = time.monotonic() + 8
            time.sleep(.25)
        self.assertEqual(status["stage"], "exited")
        self.assertEqual(status["reason"], "launch_timeout")
        self.assertEqual(status["last_stage"], "starting")
        self.assertIsNone(status["interactive_ms"])
        self.assertGreaterEqual(status["stopping_ms"] - status["started_ms"], 120000)
        self.assertLess(status["confirmed_ms"] - status["started_ms"], 126000)
        self.assertGreater(status["expires_ms"], status["stopping_ms"])
        self.assertEqual(status["cleanup"], "complete")
        until(run.observer.gone)

    def test_expiry_with_observer_and_renewed_sibling(self):
        renewable = self.launch().ready()
        original = renewable.manage("status")["expires_ms"]
        abandoned = self.launch().ready()
        grant = abandoned.manage("grant",args={"role":"observer"})
        viewer = Run(Client(CLI,grant["auth"]),abandoned.target,self.root)
        try:
            # All launch bridges have exited. Only one principal renews.
            deadline = time.monotonic() + 38
            next_renewal = time.monotonic() + 6
            samples = 0
            while True:
                now = time.monotonic()
                self.assertLess(now,deadline)
                if now >= next_renewal:
                    renewal = renewable.manage("renew",ticket=self.client.reserve())
                    self.assertGreater(renewal["expires_ms"],original)
                    next_renewal = now + 8
                status = viewer.manage("status")
                if status["stage"] == "exited":
                    break
                if deadline - now > 13:
                    self.assertEqual(node(viewer.call("tree"),"count")["label"],"0")
                    samples += 1
                time.sleep(.5)
            self.assertGreater(samples,10)
            self.assertEqual(status["reason"],"owner_expired")
            self.assertGreaterEqual(status["progress_ms"],status["expires_ms"])
            self.assertEqual(status["cleanup"],"complete")
            until(abandoned.observer.gone)
            with self.assertRaisesRegex(EngineError,"not_running"):
                abandoned.manage("renew",ticket=self.client.reserve())
            self.assertEqual(node(renewable.call("tree"),"count")["label"],"0")
            self.assertEqual(renewable.manage("status")["health"],"interactive")
        finally:
            viewer.disconnect()

    def test_suspended_supervisor_cannot_surrender_its_lock(self):
        run = self.launch().ready()
        rec = run.observer.record()
        run.observer.signal("supervisor",signal.SIGSTOP)
        try:
            until(lambda: image(rec["child"]["pid"]) is None, timeout=10)
            until(lambda: image(rec["parent"]["pid"]) is None)
            self.assertTrue(run.manage("reconcile")["held"])
            with self.assertRaisesRegex(EngineError, "busy"):
                args = self.inspect()
                args.pop("name")
                run.manage("relaunch",args=args,ticket=self.client.reserve())
        finally:
            run.observer.signal("supervisor",signal.SIGCONT)
        self.client.wait(run.target,lambda s: s["stage"]=="exited",limit=5)
        until(run.observer.gone)


if __name__ == "__main__":
    unittest.main(verbosity=2)
