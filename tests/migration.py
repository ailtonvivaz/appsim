"""Registry upgrade and rollback on copies of a closed fixture's database."""
from contextlib import closing, contextmanager
import json
import shutil
import sqlite3
import unittest

from lifecycle import EngineCase, EngineError, node, until


class Migration(EngineCase):
    def setUp(self):
        super().setUp()
        self.registry = self.root / "registry.sqlite"

    def closed_fixture(self):
        run = self.launch().ready()
        run.tap("increment")
        run.tap("save")
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        return run

    @contextmanager
    def copy(self):
        # Only the harness owns this disposable root. No open client, app or
        # engine can be present when swapping an offline SQLite database.
        original = self.registry.with_suffix(".saved")
        self.registry.rename(original)
        try:
            shutil.copy2(original, self.registry)
            yield
        finally:
            original.replace(self.registry)

    def version(self):
        with closing(sqlite3.connect(self.registry)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            return db.execute("PRAGMA user_version").fetchone()[0]

    def legacy(self, run, **edits):
        record = run.observer.record()
        for key in ("home_id", "state_id", "disposal_ticket", "last_probe_ms", "evidence"):
            record.pop(key, None)
        record.update(edits)
        with closing(sqlite3.connect(self.registry)) as db, db:
            for table in ("events", "event_counts", "prior_runs"):
                db.execute(f"DROP TABLE {table}")
            db.execute("UPDATE instances SET record=?", (json.dumps(record),))
            db.execute("PRAGMA user_version=1")
        return record

    def test_upgrade_preserves_evidence_and_restore_reopens_data(self):
        run = self.closed_fixture()
        path = self.root / "instances" / run.target["instance"] / "home"
        identity = path.stat().st_ino
        args = self.inspect()
        del args["name"]
        with self.copy():
            record = self.legacy(run)
            self.assertEqual(self.version(), 1)
            status = run.manage("status")
            self.assertEqual(status["stage"], "exited")
            self.assertIsNone(status["engine_version"])
            self.assertIsNone(status["confirmed_ms"])
            self.assertEqual(self.version(), 2)
            self.assertEqual(record, run.observer.record())
            self.assertEqual(run.manage("history")["events"], [])
            # The legacy record cannot vouch for the two writable subdirectories.
            with self.assertRaisesRegex(EngineError, "unsafe_storage"):
                run.manage("relaunch", args=args, ticket=self.client.reserve())
        self.assertEqual(path.stat().st_ino, identity)
        reply = run.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(run)
        reopened = self.track(reply).ready()
        self.assertEqual(node(reopened.call("tree"), "stored")["label"], "preferences 1 key 1")
        self.assertEqual(path.stat().st_ino, identity)

    def test_unresolved_and_newer_version_do_not_migrate(self):
        run = self.closed_fixture()
        with self.copy():
            record = self.legacy(run, stage="running", cleanup="pending")
            with self.assertRaisesRegex(EngineError, "busy"):
                run.manage("status")
            self.assertEqual(self.version(), 1)
            self.assertEqual(record, run.observer.record())
            with closing(sqlite3.connect(self.registry)) as db, db:
                self.assertFalse(db.execute("SELECT 1 FROM sqlite_master WHERE name='events'").fetchall())
                db.execute("PRAGMA user_version=99")
            with self.assertRaisesRegex(EngineError, "incompatible"):
                self.client.manage("list")
            self.assertEqual(self.version(), 99)
            self.assertEqual(record, run.observer.record())

    def test_mismatched_indexes_or_unsafe_image_are_never_authority(self):
        run = self.closed_fixture()
        for field, value in (("generation", "0"*32), ("name", "other"), ("revision", 99999),
                             ("storage", "disposed"), ("executable", "../elsewhere")):
            with self.subTest(field=field), self.copy():
                record = run.observer.record()
                record[field] = value
                with closing(sqlite3.connect(self.registry)) as db, db:
                    db.execute("UPDATE instances SET record=?", (json.dumps(record),))
                for cmd in ("reconcile", "stop", "status", "history"):
                    with self.assertRaisesRegex(EngineError, "unsafe_storage"):
                        run.manage(cmd)
                self.assertEqual(record, run.observer.record())
        self.assertEqual(run.manage("status")["storage"], "retained")


if __name__ == "__main__":
    unittest.main(verbosity=2)
