"""AC-04 reservation and cancellation checks for the two public drivers.

Only the separate observer touches the registry. It changes disposable ticket
deadlines or boot identity, never host time or the running instance's lease.
Requires the debug engine with test-hooks and the normal Counter fixture.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
from pathlib import Path
import re
import select
import sqlite3
import subprocess
import sys
import time
import unittest


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def checkpoint(name):
    print(name, flush=True)
    if not select.select([sys.stdin], [], [], 15)[0] or sys.stdin.readline() != "next\n":
        raise RuntimeError("lost test driver")


def observe():
    config = json.loads(sys.stdin.readline(4096))
    root = Path(config["root"])
    subject, generation = config["instance"], config["generation"]
    unused, valid, queued = config["tickets"]
    cause = config["cause"]
    require(cause in ("elapsed", "previous-boot"), "unexpected expiry cause")
    require(root.is_absolute() and not root.is_symlink() and (
        root.name.startswith("appsim-test-") or
        (root.name == "private-state" and root.parent.name.startswith("appsim-expiry-"))),
        "expected an isolated test root")
    require(all(re.fullmatch("[a-f0-9]{32}", value)
                for value in (subject, generation, unused, valid, queued))
            and len({unused, valid, queued}) == 3, "unexpected test identities")
    path = root / "registry.sqlite"
    require(path.is_file() and not path.is_symlink(), "missing test registry")
    with closing(sqlite3.connect(path.as_uri() + "?mode=rw", uri=True, timeout=2)) as db:
        db.row_factory = sqlite3.Row
        record, = db.execute("SELECT record FROM instances WHERE id=? AND generation=?",
                             (subject, generation)).fetchone()
        run = json.loads(record)
        require(run["stage"] == "running" and run["offline"]
                and run["bundle"] == "org.appsim.fixture.counter"
                and run["executable"] == "Counter", "expected a running offline fixture")

        def lookup(ticket):
            return db.execute("SELECT * FROM operations WHERE id=? AND caller=?",
                              (ticket, run["owner"])).fetchone()

        now = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW) // 1_000_000
        for ticket in (unused, valid, queued):
            row = lookup(ticket)
            require(row and row["state"] == "reserved" and row["boot"] == run["boot"]
                    and row["expires"] > now and row["fingerprint"] is None,
                    "expected a fresh reservation")
        with db:
            if cause == "elapsed":
                db.execute("UPDATE operations SET expires=0 WHERE id=?", (unused,))
            else:
                earlier = "00000000-0000-0000-0000-000000000000"
                require(earlier != run["boot"], "unexpected test boot")
                db.execute("UPDATE operations SET boot=? WHERE id=?", (earlier, unused))
        original = lookup(unused)
        checkpoint("invalidated")

        require(lookup(unused) == original, "refusal changed or removed the expired reservation")
        canceled = lookup(valid)
        require(canceled["state"] == "canceled" and canceled["finished_at"] is not None,
                "valid cancellation was not retained")
        pending = lookup(queued)
        require(pending["state"] == "queued" and pending["target"] == subject
                and pending["generation"] == generation and pending["fingerprint"] is not None,
                "expected the original queued input")
        with db:
            changed = db.execute("UPDATE operations SET expires=0 WHERE id=? AND state='queued'",
                                 (queued,))
            require(changed.rowcount == 1, "input left the queue")
        checkpoint("queued-expired")

        admitted = lookup(queued)
        require(admitted["state"] == "canceled" and admitted["finished_at"] is not None
                and admitted["fingerprint"] == pending["fingerprint"] and admitted["expires"] == 0,
                "cancellation lost the admitted operation")
        require(lookup(unused) == original, "maintenance or cancellation hid the rejection")
        checkpoint("verified")
        require(lookup(unused) is None and lookup(valid) == canceled and lookup(queued) == admitted,
                "maintenance removed a receipt or retained a stale reservation")


if __name__ == "__main__" and sys.argv[1:] == ["--observe"]:
    observe()
    raise SystemExit


import faults
from lifecycle import EngineCase, EngineError, center, node


class ExpiredTickets(EngineCase):
    pause = faults.Faults.pause

    def fixture(self):
        args = dict(self.inspect(), offline=True)
        return self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()

    def exercise(self, cause):
        sibling = self.fixture()
        self.assertTrue(sibling.tap("increment")["dispatched"])
        subject = self.fixture()
        tree = subject.call("tree")
        self.assertEqual(node(tree, "count")["label"], "0")
        x, y = center(node(tree, "increment"))
        point = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        # A new reserve runs maintenance. Allocate every ticket before the fault.
        unused, valid, queued = tickets = [self.client.reserve() for _ in range(3)]
        with subprocess.Popen([sys.executable, "-I", "-B", __file__, "--observe"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as observer:
            def advance(expected):
                print("next", file=observer.stdin, flush=True)
                self.assertEqual(observer.stdout.readline().strip(), expected)

            config = dict(root=str(self.root), cause=cause, tickets=tickets, **subject.target)
            print(json.dumps(config), file=observer.stdin, flush=True)
            self.assertEqual(observer.stdout.readline().strip(), "invalidated")
            for cmd in ("operation", "cancel"):
                with self.assertRaisesRegex(EngineError, "^expired$"):
                    self.client.manage(cmd, ticket=unused)
            with self.assertRaisesRegex(EngineError, "^expired$"):
                subject.call("touch", point, unused)
            with self.assertRaisesRegex(EngineError, "^expired$"):
                self.client.manage("operation", ticket=unused)
            self.assertEqual(self.client.manage("cancel", ticket=valid)["state"], "canceled")
            with self.assertRaisesRegex(EngineError, "^canceled$"):
                subject.call("touch", point, valid)
            with ThreadPoolExecutor(max_workers=1) as pool:
                with self.pause("queued") as reached:
                    tap = pool.submit(subject.call, "touch", point, queued)
                    reached()
                    advance("queued-expired")
                    self.assertEqual(self.client.manage("operation", ticket=queued)["state"], "queued")
                    self.assertEqual(self.client.manage("cancel", ticket=queued)["state"], "canceled")
                    self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
                with self.assertRaisesRegex(EngineError, "^canceled$"):
                    tap.result(timeout=6)
            self.assertEqual(node(subject.call("tree"), "count")["label"], "0")
            advance("verified")
            self.client.reserve()
            print("next", file=observer.stdin, flush=True)
            self.assertEqual(observer.wait(timeout=5), 0)
        for ticket in (valid, queued):
            self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "canceled")
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")

    def test_expired_reservation(self):
        self.exercise("elapsed")

    def test_reservation_from_an_earlier_boot(self):
        self.exercise("previous-boot")


if __name__ == "__main__":
    unittest.main(verbosity=2)
