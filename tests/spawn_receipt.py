"""Recover a lost launch through independent JSON clients after the app has exited."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
import subprocess
import threading
import unittest

import disposal_commit
import faults
from lifecycle import CLI, Client, EngineCase, EngineError, node


OBSERVER = Path(__file__).resolve().parent / "paused/spawn_observer.py"


class SpawnReceipt(EngineCase):
    pause = faults.Faults.pause
    offline = disposal_commit.DisposalCommit.offline
    reconcile_twice = disposal_commit.DisposalCommit.reconcile_twice

    def test_lost_reply_after_short_lived_exec(self):
        sibling = self.offline(Client(CLI))
        self.assertTrue(sibling.tap("increment")["dispatched"])

        def check_sibling():
            self.assertEqual(sibling.manage("status")["health"], "interactive")
            self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")

        def fresh():
            return Client(CLI, self.client.auth)

        args = dict(self.inspect("exit-on-start"), offline=True)
        ticket = self.client.reserve()
        with ExitStack() as guards:
            with self.pause("stopping") as stopping:
                with self.assertRaisesRegex(EngineError, "^disconnected$"):
                    Client(OBSERVER, self.client.auth).manage("launch", args=args, ticket=ticket)
                guards.enter_context(self.pause("pre-publication"))
                receipt = fresh().manage("operation", ticket=ticket)
                run = self.track(receipt)
                stopping()
                self.assertEqual(receipt, dict(run.target, state="dispatching"))
                self.assertTrue(fresh().manage("reconcile", run.target)["held"])

                barrier = threading.Barrier(2, timeout=5)

                def retry():
                    client = fresh()
                    barrier.wait()
                    return client.manage("launch", args=args, ticket=ticket)

                with ThreadPoolExecutor(max_workers=2) as pool:
                    first, second = pool.submit(retry), pool.submit(retry)
                    self.assertEqual(first.result(), receipt)
                    self.assertEqual(second.result(), receipt)
                with self.assertRaisesRegex(EngineError, "^conflict$"):
                    fresh().manage("launch", args=dict(args, name="changed"), ticket=ticket)
                self.assertEqual(fresh().manage("operation", ticket=ticket), receipt)
                check_sibling()

            self.reconcile_twice(run.target, "retained")
            status = fresh().manage("status", run.target)
            self.assertEqual(status["stage"], "exited")
            self.assertEqual(status["last_stage"], "starting")
            self.assertIsNotNone(status["spawned_ms"])
            self.assertIsNone(status["interactive_ms"])
            self.assertEqual(status["exit_kind"], "nonzero")
            self.assertEqual(status["exit"]["code"], 23)
            self.assertEqual([item["generation"] for item in fresh().manage("list")],
                             [run.target["generation"]])
            terminal = dict(run.target, state="unknown")
            self.assertEqual(fresh().manage("operation", ticket=ticket), terminal)
            run.cleanup()
            # The name is free again. Only the original receipt prevents a
            # late submitter from starting a second copy of this fixture.
            self.assertEqual(fresh().manage("launch", args=args, ticket=ticket), terminal)
            self.assertEqual(fresh().manage("list"), [])
            subprocess.run([OBSERVER, "verify", run.target["instance"], run.target["generation"]],
                           stdin=subprocess.DEVNULL, check=True, timeout=12)
            check_sibling()


if __name__ == "__main__":
    unittest.main()
