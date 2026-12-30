"""A confirmed renewal must reach a released launcher before the next heartbeat.

Requires the debug engine with test-hooks. The previous owner deadline is
crossed in one offline fixture, without changing either system clock.
"""
from contextlib import ExitStack, closing
import json
import os
import select
import signal
import sqlite3
import time
import unittest

import faults
from handoff import HandoffObserver, SILENCE_SECONDS, SSTOP
from lifecycle import EngineCase, node, until


def continuous_ms():
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW) // 1_000_000


class RenewalGuard(EngineCase):
    pause = faults.Faults.pause
    submit = faults.Faults.submit

    def near_expiry(self, stack):
        args = dict(self.inspect("normal"), offline=True)
        ticket = self.client.reserve()
        with self.pause("admitted") as admitted:
            proc = stack.enter_context(self.submit(self.client, "launch", ticket, args))
            self.assertEqual(admitted()["pid"], proc.pid)
            run = self.track(self.client.manage("operation", ticket=ticket))
            record = run.observer.record()
            self.assertEqual(record["operation"], ticket)
            self.assertEqual(record["stage"], "reserved")
            self.assertIsNone(record["supervisor"])
            self.assertTrue(record["offline"])
            # Simulate an admission that has used most of its lease. Only
            # shorten the initial grant, before either owner has read it.
            old = continuous_ms() + 3000
            self.assertLess(old, record["expires_ms"])
            record["expires_ms"] = old
            with closing(sqlite3.connect(self.root / "registry.sqlite")) as db, db:
                changed = db.execute(
                    "UPDATE instances SET record=? WHERE id=? AND generation=? AND revision=0",
                    (json.dumps(record), run.target["instance"], run.target["generation"]))
                self.assertEqual(changed.rowcount, 1)
        self.assertEqual(proc.wait(timeout=5), 0)
        self.assertEqual(json.loads(proc.stdout.read())["ok"], run.target)
        return run, old

    def test_renewal_reaches_launcher_before_next_beat(self):
        sibling = self.track(self.client.manage(
            "launch", args=dict(self.inspect("swift-uikit"), offline=True),
            ticket=self.client.reserve())).ready()
        self.assertTrue(sibling.tap("increment")["dispatched"])
        renewal = self.client.reserve()
        with ExitStack() as stack:
            with self.pause("pre-release") as pending:
                run, old = self.near_expiry(stack)
                observer = HandoffObserver(run, pending())
                # close() resumes the exact suspended process on every error.
                stack.callback(observer.close)
                self.assertEqual(run.observer.record()["expires_ms"], old)
                state = self.root / "instances" / run.target["instance"] / "state"
                hold = state / "wait-before-exec"
                hold.touch(exist_ok=False)
                stack.callback(hold.unlink, missing_ok=True)
                start = time.monotonic_ns()

            # Reaching this hook proves the launcher consumed G and the old
            # grant. Release resets the supervisor's one-second beat interval.
            until((state / "hit-before-exec").is_file, timeout=1)
            renewed = run.manage("renew", ticket=renewal)["expires_ms"]
            ack = continuous_ms()
            self.assertLess(ack, old)
            self.assertGreater(renewed, old)
            observer.send("supervisor", signal.SIGSTOP)
            paused_ms = (time.monotonic_ns() - start) / 1e6
            self.assertLess(paused_ms, 1000, "a periodic heartbeat may have intervened")
            self.assertEqual(run.observer.record()["expires_ms"], renewed)
            until(lambda: continuous_ms() >= old, timeout=4)
            self.assertLess(continuous_ms(), renewed)
            observer.check("parent")
            observer.check("child")
            self.assertEqual(observer.check("supervisor").state, SSTOP)

            # Observe the kernel event before allowing the supervisor to
            # forward another pulse, stop the run or reconcile anything.
            end = start + SILENCE_SECONDS * 1_000_000_000 - 250_000_000
            hold.unlink()
            remaining = (end - time.monotonic_ns()) / 1e9
            self.assertGreater(remaining, 0)
            events = observer.queue.control(None, 6, remaining)
            observed = time.monotonic_ns()
            self.assertEqual(len(events), 1)
            event = events[0]
            self.assertFalse(event.flags & select.KQ_EV_ERROR)
            self.assertEqual(event.ident, observer.pid("child"))
            executed = bool(event.fflags & select.KQ_NOTE_EXEC)
            exited = bool(event.fflags & select.KQ_NOTE_EXIT)
            print(json.dumps(dict(
                ack_before_old_expiry_ms=old - ack, paused_by_ms=round(paused_ms, 3),
                event_by_ms=round((observed - start) / 1e6, 3), exec_events=int(executed),
                exit_code=os.waitstatus_to_exitcode(event.data) if exited else None)), flush=True)
            self.assertLess(observed, end)
            self.assertEqual(observer.check("supervisor").state, SSTOP)
            self.assertTrue(executed)
            self.assertFalse(exited or event.fflags & select.KQ_NOTE_FORK)
            observer.send("supervisor", signal.SIGCONT)

            until(lambda: run.manage("status")["health"] == "interactive", timeout=8)
            observer.check("child", app=True)
            self.assertEqual(run.manage("status")["expires_ms"], renewed)
            self.assertEqual(node(run.call("tree"), "count")["label"], "0")
            run.cleanup()
            observer.wait_exit("child", time.monotonic_ns() + 1_000_000_000)
            self.assertFalse(observer.execs or observer.forked)  # No second exec.
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
        self.assertEqual(sibling.manage("status")["health"], "interactive")


if __name__ == "__main__":
    unittest.main(verbosity=2)
