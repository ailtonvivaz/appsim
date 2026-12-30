"""Owner stop must remain available during simultaneous management and registry contention."""
from contextlib import ExitStack, closing, contextmanager
import os
import select
import socket
import sqlite3
import time
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, count_fds, image, until


@contextmanager
def partial_management(root, record):
    if not record["offline"] or record["bundle"] != "org.appsim.fixture.counter":
        raise RuntimeError("expected an isolated offline counter")
    supervisor = record["supervisor"]["pid"]
    # The macOS UNIX socket path limit requires a relative address. Use
    # only the management endpoint of this test's newly created generation.
    endpoint = record["generation"] + ".manage.sock"
    if not (root / endpoint).is_socket() or (root / endpoint).is_symlink():
        raise RuntimeError("invalid management fixture")
    baseline = count_fds(supervisor)
    with ExitStack() as held:
        pending = []
        previous = os.getcwd()
        try:
            os.chdir(root)
            opened = time.monotonic()
            for _ in range(4):
                peer = held.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
                peer.settimeout(1)
                peer.connect(endpoint)
                peer.sendall(b"{")
                pending.append(peer)
        finally:
            os.chdir(previous)
        until(lambda: count_fds(supervisor) >= baseline + len(pending), timeout=1)
        yield pending, opened


class ManagementCapacity(EngineCase):
    def test_owner_stop_with_four_partial_management_reads_and_exclusive_writer(self):
        args = dict(self.inspect(), offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        record = run.observer.record()
        self.assertTrue(record["offline"])
        self.assertEqual(record["generation"], run.target["generation"])
        child = record["child"]["pid"]
        supervisor = record["supervisor"]["pid"]
        expected = self.root / "instances" / run.target["instance"] / "app.app" / record["executable"]
        self.assertEqual(image(child), expected)
        self.assertEqual(image(supervisor), CLI)
        readers = {role: Client(CLI, run.manage("grant", args={"role": role})["auth"])
                   for role in ("observer", "driver", "dispose")}

        ticket = self.client.reserve()
        with partial_management(self.root, record) as (pending, opened):
            # Overflow capacity belongs only to stop. A renewal cannot reach
            # its queue or consume a ticket, even with valid owner authority.
            with self.assertRaisesRegex(EngineError, "^busy$"):
                run.manage("renew", ticket=ticket)
            self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
            self.assertEqual(self.client.manage("cancel", ticket=ticket)["state"], "canceled")
            with closing(sqlite3.connect(self.root / "registry.sqlite", timeout=1)) as db:
                db.execute("BEGIN EXCLUSIVE")
                try:
                    for role, reader in readers.items():
                        with self.subTest(role=role):
                            with self.assertRaisesRegex(EngineError, "^denied$"):
                                reader.manage("stop", run.target)
                            self.assertEqual(image(child), expected)

                    # No partial request has timed out or been rejected. A
                    # successful stop must not rely on the five-second expiry.
                    self.assertFalse(select.select(pending, [], [], 0)[0])
                    start = time.monotonic()
                    reply = run.manage("stop")
                    accepted = time.monotonic()
                    self.assertIs(reply["accepted"], True)
                    self.assertLess(accepted - start, 2)
                    self.assertLess(accepted - opened, 5)
                    until(lambda: image(child) is None, timeout=5.5 - (accepted - start))
                    print("Owner stop under contention, ms",
                          dict(accepted=round(1000 * (accepted - start)),
                               child_gone=round(1000 * (time.monotonic() - start))), flush=True)
                    self.assertTrue(db.in_transaction)
                finally:
                    db.rollback()

        # Closing the registry transaction can race the supervisor's final
        # write. Reconcile after release without issuing a second stop.
        def closed():
            try:
                status = run.manage("reconcile")
            except EngineError as error:
                if str(error) != "busy":
                    raise
                return False
            return not status.get("held") and status["stage"] == "exited" and status["cleanup"] == "complete"

        until(closed, timeout=10)
        until(run.observer.gone)
        self.assertEqual(run.manage("status")["storage"], "retained")
        # EngineCase disposes the retained instance and checks for residue.


if __name__ == "__main__":
    unittest.main(verbosity=2)
