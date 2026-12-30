"""AC-02 transport interruptions using the JSON client and a test-only observer."""
from concurrent.futures import ThreadPoolExecutor
import json
import time
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, center, exchange, node, until


ADAPTER = ROOT / "tests/paused/traffic_observer.py"
MANAGEMENT_SECONDS = 2
RECOVERY_SECONDS = 10


class TrafficLimits(EngineCase):
    def offline_counter(self, owner):
        args = dict(self.inspect("swift-uikit"), offline=True)
        target = owner.manage("launch", args=args, ticket=owner.reserve())
        run = Run(owner, target, self.root)
        self.runs.append(run)
        return run.ready()

    def test_invalid_frames_and_blocked_readers_leave_management_available(self):
        sibling = self.offline_counter(Client(CLI))
        self.assertTrue(sibling.tap("increment")["dispatched"])
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
        run = self.offline_counter(self.client)
        tree = run.call("tree")
        self.assertEqual(node(tree, "count")["label"], "0")
        x, y = center(node(tree, "increment"))
        args = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        faulty = Client(ADAPTER, self.client.auth)

        def interrupt(case, ticket=""):
            # The adapter forwards the real hello before changing the next
            # frame. Only test-coordination files are shared with the driver.
            (self.root / "traffic-case").write_text(case)
            expected = {"queue": "outcome_unknown", "unread": "disconnected"}
            with faulty.process("control") as proc:
                exchange(proc, 2, faulty.auth, "hello", run.target)
                with self.assertRaisesRegex(EngineError, "^" + expected.get(case, "wrong_reply") + "$"):
                    if case == "unread":
                        exchange(proc, 2, faulty.auth, "shot", run.target, {"scale": 3})
                    else:
                        exchange(proc, 2, faulty.auth, "touch", run.target, args, ticket)
            self.assertEqual(proc.returncode, 0)
            peaks = json.loads((self.root / ("traffic-ok-" + case)).read_text())
            self.assertEqual(len(peaks), 4)
            print("JSON traffic", case, "supervisor delta and bridge peak (FDs, bytes)", peaks)

        fresh = Client(CLI, self.client.auth)
        for case in ("malformed", "oversized", "queue"):
            with self.subTest(case=case):
                ticket = self.client.reserve()
                interrupt(case, ticket)
                if case == "queue":
                    until(lambda: fresh.manage("operation", ticket=ticket)["state"] == "rejected")
                    result = fresh.manage("operation", ticket=ticket)["result"]
                    self.assertEqual(result["error"], "deadline")
                else:
                    self.assertEqual(fresh.manage("operation", ticket=ticket)["state"], "reserved")
                    self.assertEqual(fresh.manage("cancel", ticket=ticket)["state"], "canceled")
                run.disconnect()
                self.assertEqual(node(run.call("tree"), "count")["label"], "0")

        ticket = self.client.reserve()
        with ThreadPoolExecutor(max_workers=2) as pool:
            partial = pool.submit(interrupt, "partial", ticket)
            until((self.root / "traffic-ready-partial").is_file, timeout=3)
            self.assertEqual(node(run.call("tree"), "count")["label"], "0")
            blocked = pool.submit(interrupt, "unread")
            until((self.root / "traffic-ready-unread").is_file, timeout=3)
            # Both faults and all eight incomplete live exchanges are active.
            start = time.monotonic()
            self.assertEqual(fresh.manage("status", run.target)["stage"], "running")
            queried = time.monotonic()
            self.assertLess(queried - start, MANAGEMENT_SECONDS)
            self.assertIs(fresh.manage("stop", run.target)["accepted"], True)
            self.assertLess(time.monotonic() - queried, MANAGEMENT_SECONDS)
            self.assertFalse(partial.done() or blocked.done())
            blocked.result(timeout=4)
            partial.result(timeout=6)

        self.assertEqual(fresh.manage("operation", ticket=ticket)["state"], "reserved")
        self.assertEqual(fresh.manage("cancel", ticket=ticket)["state"], "canceled")

        def closed():
            status = fresh.manage("reconcile", run.target)
            return status["stage"] == "exited" and status["cleanup"] == "complete"

        until(closed, timeout=RECOVERY_SECONDS)
        until(run.observer.gone, timeout=4)
        self.assertEqual(sibling.manage("status")["health"], "interactive")
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
