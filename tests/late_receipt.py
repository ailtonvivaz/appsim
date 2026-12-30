"""Delay the real control reply across a generation change in a debug engine."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
import time
import unittest

import faults
from lifecycle import CLI, Client, EngineCase, EngineError, Run, image, node, until


class LateReceipt(EngineCase):
    pause = faults.Faults.pause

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

    def test_late_tap_failure_cannot_complete_a_replacement_launch(self):
        other = Client(CLI)
        target = other.manage("launch", args=dict(self.inspect(), offline=True), ticket=other.reserve())
        sibling = Run(other, target, self.root)
        self.runs.append(sibling)
        sibling.ready()
        child = sibling.observer.record()["child"]
        self.assertTrue(sibling.tap("increment")["dispatched"])

        def check_sibling():
            self.assertEqual(sibling.observer.record()["child"], child)
            self.assertEqual(sibling.manage("status")["health"], "interactive")
            self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")

        check_sibling()
        args = dict(self.inspect("exit-on-tap"), offline=True)
        original = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve()))
        self.addCleanup(original.disconnect)
        ready = original.ready().manage("status")
        self.assertEqual(node(original.call("tree"), "count")["label"], "0")
        ticket = self.client.reserve()
        replacement = self.client.reserve()
        sibling.manage("renew", ticket=sibling.client.reserve())

        def relaunch():
            owner = Client(CLI, self.client.auth)
            request = dict(path=args["path"], build=args["build"])
            target = owner.manage("relaunch", original.target, request, replacement)
            current = Run(owner, target, self.root)
            # Keep the cleanup target current even on assertion failure.
            self.runs[self.runs.index(original)] = current
            return current

        with ThreadPoolExecutor(max_workers=2) as pool, ExitStack() as waiting:
            late = waiting.enter_context(self.pause("late-reply"))
            with self.pause("dispatching") as dispatch:
                deadline = time.monotonic() + 6
                tap = pool.submit(original.tap, "increment", ticket)
                self.assertEqual(dispatch()["pid"], original.observer.record()["supervisor"]["pid"])
                fresh = Client(CLI, self.client.auth)
                action = fresh.manage("operation", ticket=ticket)
                self.assertEqual(action["state"], "dispatching")
                for field in original.target:
                    self.assertEqual(action[field], original.target[field])

            self.assertEqual(late()["pid"], original.proc.pid)
            fresh.wait(original.target, lambda status: status["stage"] == "exited", limit=6)
            until(original.observer.gone, timeout=6)
            closed = fresh.manage("reconcile", original.target)
            self.assertEqual(closed["cleanup"], "complete")
            self.assertEqual(closed["storage"], "retained")
            self.assertEqual(closed["interactive_ms"], ready["interactive_ms"])
            self.assertEqual(closed["last_stage"], "running")
            self.assertEqual(closed["exit_kind"], "nonzero")
            self.assertEqual(closed["exit"]["code"], 24)
            self.assertIsNotNone(closed["confirmed_ms"])
            check_sibling()
            receipt = fresh.manage("operation", ticket=ticket)
            self.assertEqual(receipt["state"], "unknown")
            for field in original.target:
                self.assertEqual(receipt[field], original.target[field])

            with self.pause("launch-reply") as launched:
                launch = pool.submit(relaunch)
                supervisor = launched()["child"]
                self.assertEqual(image(supervisor), CLI)
                pending = fresh.manage("operation", ticket=replacement)
                self.assertEqual(pending["instance"], original.target["instance"])
                self.assertNotEqual(pending["generation"], original.target["generation"])
                self.assertEqual(pending["state"], "dispatching")
                self.assertNotIn("result", pending)
                self.assertFalse(tap.done())
                waiting.close()
                with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
                    tap.result(timeout=max(0, deadline - time.monotonic()))
                self.assertLess(time.monotonic(), deadline)
                self.assertEqual(fresh.manage("operation", ticket=replacement), pending)
                self.assertFalse(launch.done())
            current = launch.result(timeout=6)

        # A second exchange on the original pipe also checks reply framing.
        with self.assertRaisesRegex(EngineError, "^stale_generation$"):
            original.call("tree")
        original.disconnect()
        self.assertEqual(current.target["generation"], pending["generation"])
        launched = fresh.manage("operation", ticket=replacement)
        self.assertEqual(launched["state"], "complete")
        self.assertEqual(launched["result"]["value"], current.target)
        archived = fresh.manage("previous", original.target)
        self.assertEqual(archived["confirmed_ms"], closed["confirmed_ms"])
        self.assertEqual(archived["exit"]["code"], 24)
        current.ready()
        self.assertEqual(current.observer.record()["supervisor"]["pid"], supervisor)
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            current.tap("increment", ticket)
        self.assertTrue(current.tap("inert")["dispatched"])
        self.assertEqual(node(current.call("tree"), "count")["label"], "0")
        self.assertEqual(fresh.manage("operation", ticket=ticket), receipt)
        current.cleanup()
        self.runs.remove(current)
        check_sibling()


if __name__ == "__main__":
    unittest.main()
