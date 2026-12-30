"""Fail publication of a new offline fixture's storage with debug test-hooks."""
from contextlib import ExitStack, closing, contextmanager
import json
import os
from pathlib import Path
import sqlite3
import unittest

import disposal_commit
import faults
from lifecycle import CLI, Client, EngineCase, image, node, until


class StorageAdmission(EngineCase):
    pause = faults.Faults.pause
    submit = faults.Faults.submit
    offline = disposal_commit.DisposalCommit.offline
    reconcile_twice = disposal_commit.DisposalCommit.reconcile_twice

    def tearDown(self):
        # A failed disposal must not prevent cleanup of its sibling.
        with ExitStack() as cleanup:
            cleanup.callback(self.temp.cleanup)
            cleanup.callback(super().tearDown)
            for run in self.runs:
                cleanup.callback(run.cleanup)
            self.runs.clear()

    @contextmanager
    def reject_publication(self, run, field):
        self.assertIn(field, ("storage_id", "home_id"))
        instance, generation = run.target["instance"], run.target["generation"]
        for value in (instance, generation):
            self.assertRegex(value, r"\A[0-9a-f]{32}\Z")
        database = self.root / "registry.sqlite"
        self.assertEqual(database.resolve(strict=True),
                         Path(self.temp.name).resolve(strict=True) / "registry.sqlite")
        self.assertTrue(database.is_file())
        self.assertEqual(database.stat().st_nlink, 1)
        record = run.observer.record()
        self.assertEqual((record["instance"], record["generation"]), (instance, generation))
        self.assertEqual(record["bundle"], "org.appsim.fixture.counter")
        self.assertIs(record["offline"], True)
        self.assertEqual(record["stage"], "reserved")
        for key in ("supervisor", "storage_id", "home_id", "state_id"):
            self.assertIsNone(record[key])
        self.assertFalse(os.path.lexists(self.root / "instances" / instance))

        # The supervisor uses a separate connection, so a TEMP trigger would
        # miss the write. Keep rejecting retries until the supervisor exits.
        with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True,
                                     isolation_level=None)) as db:
            db.execute(f"""
                CREATE TRIGGER fail_storage_publication BEFORE UPDATE OF record ON instances
                WHEN OLD.id = '{instance}' AND NEW.id = OLD.id
                  AND OLD.generation = '{generation}' AND NEW.generation = OLD.generation
                  AND json_extract(OLD.record, '$.stage') = 'preparing'
                  AND json_extract(OLD.record, '$.offline') = 1
                  AND json_type(OLD.record, '$.{field}') = 'null'
                  AND json_type(NEW.record, '$.{field}.dev') = 'integer'
                  AND json_type(NEW.record, '$.{field}.ino') = 'integer'
                BEGIN
                    SELECT RAISE(ABORT, 'fixture identity publication failed');
                END
            """)
            try:
                yield
            finally:
                db.execute("DROP TRIGGER fail_storage_publication")

    def interrupted_launch(self, args, field):
        ticket = self.client.reserve()
        with ExitStack() as resources:
            with self.pause("admitted") as reached:
                proc = resources.enter_context(self.submit(self.client, "launch", ticket, args))
                self.assertEqual(reached()["pid"], proc.pid)
                receipt = self.client.manage("operation", ticket=ticket)
                self.assertEqual(receipt["state"], "dispatching")
                run = self.track(receipt)
                resources.enter_context(self.reject_publication(run, field))
            self.assertEqual(proc.wait(timeout=6), 0)
            self.assertEqual(json.loads(proc.stdout.read())["ok"], run.target)
            until(lambda: run.observer.record()["supervisor"] is not None)
            supervisor = run.observer.record()["supervisor"]
            until(lambda: image(supervisor["pid"]) is None)
            record = run.observer.record()
            self.assertIsNone(record[field])
            self.assertIsNone(record["parent"])
            self.assertIsNone(record["child"])
            self.assertTrue(run.observer.gone())
            if record["cleanup"] == "complete":
                self.check_storage(record)
        return run

    def check_storage(self, record):
        # A retained record may own an already published base, but never
        # leave an unbound directory behind a claim of complete cleanup.
        base = self.root / "instances" / record["instance"]
        for key, path in (("storage_id", base), ("home_id", base / "home"),
                          ("state_id", base / "state")):
            if record[key] is None:
                self.assertFalse(os.path.lexists(path), f"unpublished {key} survived cleanup")
            else:
                self.assertTrue(path.is_dir() and not path.is_symlink())
                info = path.stat()
                self.assertEqual(record[key], dict(dev=info.st_dev, ino=info.st_ino))
        self.assertFalse(os.path.lexists(self.root / "trash" / record["instance"]))

    def exercise(self, field):
        sibling = self.offline(Client(CLI))
        self.assertTrue(sibling.tap("increment")["dispatched"])
        child = sibling.observer.record()["child"]

        def check_sibling():
            self.assertEqual(sibling.manage("status")["health"], "interactive")
            self.assertEqual(sibling.observer.record()["child"], child)
            self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")

        args = dict(self.inspect("swift-uikit"), offline=True)
        run = self.interrupted_launch(args, field)
        check_sibling()
        self.reconcile_twice(run.target, "retained")
        status = run.manage("status")
        self.assertEqual((status["stage"], status["last_stage"]), ("exited", "preparing"))
        self.assertIsNotNone(status["confirmed_ms"])
        for key in ("spawned_ms", "channel_ms", "interactive_ms", "exit"):
            self.assertIsNone(status[key])

        record = run.observer.record()
        self.assertIsNone(record[field])
        self.check_storage(record)
        # RAISE(ABORT) rolls back the statement. The supervisor's constraint
        # error proves the targeted write was attempted, even after rollback.
        self.assertEqual(status["reason"], "conflict")
        check_sibling()

        disposer = Client(CLI, run.manage("grant", args={"role": "dispose"})["auth"])
        ticket = disposer.reserve()
        final = disposer.manage("dispose", run.target, ticket=ticket)
        self.assertEqual(final["storage"], "disposed")
        self.assertEqual(disposer.manage("operation", ticket=ticket),
                         dict(run.target, state="complete", result={"value": final}))
        self.assertEqual(run.manage("reconcile"), final)
        for directory in ("instances", "trash"):
            self.assertFalse(os.path.lexists(self.root / directory / run.target["instance"]))
        self.assertEqual(self.client.manage("list"), [])
        self.assertTrue(run.observer.gone())

        fresh = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        for key in ("instance", "generation"):
            self.assertNotEqual(fresh.target[key], run.target[key])
        self.assertEqual(fresh.manage("status")["name"], args["name"])
        self.assertIs(fresh.call("hello")["offline"], True)
        self.assertEqual(node(fresh.call("tree"), "count")["label"], "0")
        check_sibling()

    def test_storage_identity_write_fails(self):
        self.exercise("storage_id")

    def test_home_identity_write_fails(self):
        self.exercise("home_id")


if __name__ == "__main__":
    unittest.main(verbosity=2)
