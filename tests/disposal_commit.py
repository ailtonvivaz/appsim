"""Exercise both durable storage transitions of a real, offline fixture disposal."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import os
from pathlib import Path
import sqlite3
import threading
import time
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


class DisposalCommit(EngineCase):
    def offline(self, owner):
        args = dict(self.inspect("swift-uikit"), offline=True)
        target = owner.manage("launch", args=args, ticket=owner.reserve())
        run = Run(owner, target, self.root)
        self.runs.append(run)
        run.ready()
        self.assertIs(run.call("hello")["offline"], True)
        return run

    @contextmanager
    def abort_transition(self, target, before):
        after = {"retained": "disposing", "disposing": "disposed"}[before]
        instance, generation = target["instance"], target["generation"]
        for value in (instance, generation):
            self.assertRegex(value, r"\A[0-9a-f]{32}\Z")
        database = self.root / "registry.sqlite"
        self.assertEqual(database.resolve(strict=True),
                         Path(self.temp.name).resolve(strict=True) / "registry.sqlite")
        self.assertEqual(database.stat().st_nlink, 1)
        # A TEMP trigger would only affect this connection. Scope a regular
        # trigger to this test database and the one generation under test.
        with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True,
                                     isolation_level=None)) as db:
            db.execute(f"""
                CREATE TRIGGER fail_disposal_commit BEFORE UPDATE OF record ON instances
                WHEN OLD.id = '{instance}' AND OLD.generation = '{generation}'
                  AND json_extract(OLD.record, '$.storage') = '{before}'
                  AND json_extract(NEW.record, '$.storage') = '{after}'
                BEGIN
                    SELECT RAISE(ABORT, 'fixture disposal write failed');
                END
            """)
            try:
                yield
            finally:
                db.execute("DROP TRIGGER fail_disposal_commit")

    def reconcile_twice(self, target, expected):
        barrier = threading.Barrier(2, timeout=5)

        def recover():
            client = Client(CLI, self.client.auth)
            barrier.wait()
            end = time.monotonic() + 10
            while time.monotonic() < end:
                try:
                    status = client.manage("reconcile", target)
                    if not status.get("held"):
                        self.assertEqual(status["storage"], expected)
                        self.assertEqual(status["cleanup"], "complete")
                        return status
                except EngineError as error:
                    if str(error) != "busy":
                        raise
                time.sleep(0.04)
            self.fail("disposal recovery did not converge")

        with ThreadPoolExecutor(max_workers=2) as pool:
            first, second = pool.submit(recover), pool.submit(recover)
            self.assertEqual(first.result(), second.result())

    def exercise(self, before):
        sibling = self.offline(Client(CLI))
        sibling.tap("increment")
        sibling_child = sibling.observer.record()["child"]

        def check_sibling():
            self.assertEqual(sibling.manage("status")["health"], "interactive")
            self.assertEqual(sibling.observer.record()["child"], sibling_child)
            self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")

        run = self.offline(self.client)
        run.disconnect()
        run.manage("stop")
        stopped = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        self.assertEqual((stopped["storage"], stopped["cleanup"]), ("retained", "complete"))
        until(run.observer.gone)
        check_sibling()

        base = self.root / "instances" / run.target["instance"]
        trash = self.root / "trash" / run.target["instance"]
        original = base.stat()
        marker = base / "home/Documents/marker"
        marker.write_bytes(b"retained")
        grant = run.manage("grant", args={"role": "dispose"})["auth"]
        disposer = Client(CLI, grant)
        ticket = disposer.reserve()
        with self.abort_transition(run.target, before):
            with self.assertRaisesRegex(EngineError, "^(conflict|storage_failed|outcome_unknown)$") as failure:
                disposer.manage("dispose", run.target, ticket=ticket)

        early = before == "retained"
        self.assertEqual(run.manage("status")["storage"], before)
        self.assertEqual(os.path.lexists(base), early)
        self.assertFalse(os.path.lexists(trash))
        pending = disposer.manage("operation", ticket=ticket)
        check_sibling()
        self.reconcile_twice(run.target, "retained" if early else "disposed")

        receipt = disposer.manage("operation", ticket=ticket)
        self.assertEqual(disposer.manage("dispose", run.target, ticket=ticket), receipt)
        if early:
            # No durable intent authorizes deletion. Only a new request may proceed.
            self.assertEqual(receipt, dict(run.target, state="rejected",
                                           result={"error": str(failure.exception)}))
            self.assertTrue(os.path.samestat(original, base.stat()))
            self.assertEqual(marker.read_bytes(), b"retained")
            ticket = disposer.reserve()
            self.assertEqual(disposer.manage("dispose", run.target, ticket=ticket)["storage"], "disposed")
            receipt = disposer.manage("operation", ticket=ticket)
        else:
            # The removal is already durable. Recovery must finish the original receipt.
            self.assertEqual(pending, dict(run.target, state="dispatching"))

        final = run.manage("reconcile")
        self.assertEqual(final["storage"], "disposed")
        self.assertEqual(receipt, dict(run.target, state="complete", result={"value": final}))
        self.assertEqual(disposer.manage("dispose", run.target, ticket=ticket), receipt)
        self.assertFalse(os.path.lexists(base))
        self.assertFalse(os.path.lexists(trash))
        self.assertEqual(self.client.manage("list"), [])
        self.assertTrue(run.observer.gone())
        check_sibling()

    def test_failure_before_disposal_intent_keeps_the_original_data(self):
        self.exercise("retained")

    def test_failure_after_removal_recovers_the_original_receipt(self):
        self.exercise("disposing")


if __name__ == "__main__":
    unittest.main(verbosity=2)
