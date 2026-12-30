"""Interrupt the temporary owner's disposal commits. Requires debug test-hooks."""
from contextlib import closing
import json
import select
import time
import unittest

import run_cli
from lifecycle import CLI, image, until


class RunDisposal(unittest.TestCase):
    setUp = run_cli.RunCommand.setUp
    start = run_cli.RunCommand.start
    check = run_cli.RunCommand.check
    registry_when_running = run_cli.RunCommand.registry_when_running
    verify_closed = run_cli.RunCommand.verify_closed

    def block_one_commit(self, db, record, wait, before_intent):
        # A SHARED reader allows the engine to write its rollback journal
        # but prevents COMMIT. Release on deletion of that exact journal,
        # not a guessed delay between two independent SQLite busy budgets.
        self.assertEqual(db.execute("PRAGMA journal_mode").fetchone(), ("delete",))
        journal = self.state / "registry.sqlite-journal"
        db.execute("BEGIN")
        try:
            current = record()
            self.assertTrue(current["offline"])
            self.assertEqual((current["stage"], current["cleanup"]), ("exited", "complete"))
            self.assertEqual(current["storage"], "retained" if before_intent else "disposing")
            (ticket, state), = db.execute(
                "SELECT id, state FROM operations WHERE caller=? AND target=? AND generation=?",
                (current["disposal"], current["instance"], current["generation"]))
            self.assertEqual(state, "queued" if before_intent else "dispatching")
            self.assertFalse(journal.exists())
            wait.unlink()
            until(journal.is_file, timeout=2)
            with journal.open("rb") as file, closing(select.kqueue()) as queue:
                deleted = select.kevent(file.fileno(), filter=select.KQ_FILTER_VNODE,
                                        flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                        fflags=select.KQ_NOTE_DELETE)
                events = queue.control([deleted], 1, 3)
        finally:
            db.rollback()
        self.assertEqual(len(events), 1, "expected the blocked commit to roll back")
        self.assertFalse(events[0].flags & select.KQ_EV_ERROR)
        self.assertTrue(events[0].fflags & select.KQ_NOTE_DELETE)
        return ticket

    def exercise(self, point):
        before_intent = point == "disposal-queued"
        with self.start("--offline", "--no-viewer", "--duration", "15") as process:
            db, record = self.registry_when_running()
            original = record()
            self.assertTrue(original["offline"])
            self.assertEqual(original["bundle"], "org.appsim.fixture.counter")
            wait, hit = (self.state / (prefix + point) for prefix in ("wait-", "hit-"))
            wait.touch(exist_ok=False)
            try:
                started = time.monotonic()
                process.terminate()
                until(lambda: hit.is_file() or process.poll() is not None, timeout=7)
                self.assertTrue(hit.is_file(), "expected a debug engine with test-hooks")
                self.assertEqual(image(json.loads(hit.read_bytes())["pid"]), CLI)
                first = self.block_one_commit(db, record, wait, before_intent)
            finally:
                wait.unlink(missing_ok=True)

            def receipts():
                rows = db.execute(
                    "SELECT id, state, response FROM operations WHERE caller=?", (original["disposal"],))
                return {key: (state, json.loads(value) if value else None) for key, state, value in rows}

            if before_intent:
                until(lambda: receipts()[first][0] != "queued", timeout=3)
                self.assertEqual(receipts()[first], ("rejected", {"error": "busy"}))
            self.assertIn("stopped and disposed", self.check(process, 143, timeout=14))
            self.assertLess(time.monotonic() - started, 12)

        closed = self.verify_closed()
        self.assertTrue(all(closed[k] == original[k] for k in ("instance", "generation")))
        final = receipts()
        self.assertEqual(len(final), 2 if before_intent else 1)
        if before_intent:
            self.assertEqual(final.pop(first), ("rejected", {"error": "busy"}))
        (key, (state, response)), = final.items()
        self.assertTrue(key == closed["disposal_ticket"])
        self.assertEqual(state, "complete")
        self.assertEqual(response["value"]["storage"], "disposed")
        self.assertTrue(all(response["value"][k] == original[k] for k in ("instance", "generation")))

    def test_rejected_busy_before_intent_allows_one_new_ticket(self):
        self.exercise("disposal-queued")

    def test_failed_commit_after_removal_recovers_the_original_ticket(self):
        self.exercise("removed")


if __name__ == "__main__":
    unittest.main(verbosity=2)
