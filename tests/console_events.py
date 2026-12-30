"""Generation-local console coverage using synthetic stdout and stderr only."""

import json
import time
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


MARKER = "console-private-canary"
LEVELS = ("debug", "info", "warning", "error", "fault")


class ConsoleCase(EngineCase):
    def start(self, level=None, previous=None):
        args = dict(self.inspect("console"), offline=True, history=True)
        if level is not None:
            args["console_level"] = level
        if previous is None:
            target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        else:
            previous.disconnect()
            previous.manage("stop")
            self.client.wait(previous.target, lambda s: s["stage"] == "exited")
            until(previous.observer.gone)
            del args["name"]
            target = previous.manage("relaunch", args=args, ticket=self.client.reserve())
            self.runs.remove(previous)
        run = self.track(target).ready()
        if previous is not None:
            self.assertEqual(run.target["instance"], previous.target["instance"])
            self.assertNotEqual(run.target["generation"], previous.target["generation"])
        hello = run.call("hello")
        status = run.manage("status")
        self.assertIs(hello["offline"], True)
        if level is None:
            self.assertNotIn("console", hello["commands"])
            self.assertNotIn("console_level", hello)
            self.assertNotIn("console_level", status)
        else:
            self.assertIn("console", hello["commands"])
            self.assertEqual(hello["console_level"], level)
            self.assertEqual(status["console_level"], level)
            self.assertEqual(self.page(run)["level"], level)
        return run

    def page(self, run, after=0, limit=64):
        page = run.call("console", {"after": after, "limit": limit})
        self.assertFalse(MARKER in json.dumps(page), "private output escaped the projection")
        self.assertEqual(set(page), {"sequence", "partial", "level", "oldest", "next", "more",
                                     "overwritten", "expired", "entries"})
        self.assertIs(page["partial"], True)
        self.assertIs(type(page["more"]), bool)
        for key in ("sequence", "oldest", "next", "overwritten", "expired"):
            self.assertIs(type(page[key]), int)
            self.assertGreaterEqual(page[key], 0)
        self.assertGreater(page["sequence"], 0)
        if page["oldest"]:
            self.assertEqual(page["oldest"], 1 + page["overwritten"] + page["expired"])
        entries = page["entries"]
        self.assertLessEqual(len(entries), limit)
        if page["more"]:
            self.assertEqual(len(entries), limit)
        first = max(after + 1, page["oldest"])
        self.assertEqual([e["id"] for e in entries], list(range(first, first + len(entries))))
        self.assertEqual(page["next"], entries[-1]["id"] if entries else after)
        elapsed = 0
        for e in entries:
            self.assertEqual(set(e), {"id", "source", "level", "elapsed_ms",
                                      "inferred", "event", "truncated"})
            self.assertIs(type(e["elapsed_ms"]), int)
            self.assertGreaterEqual(e["elapsed_ms"], elapsed)
            elapsed = e["elapsed_ms"]
            self.assertIn(e["source"], ("stdout", "stderr"))
            self.assertGreaterEqual(LEVELS.index(e["level"]), LEVELS.index(page["level"]))
            self.assertIs(type(e["inferred"]), bool)
            self.assertIs(type(e["truncated"]), bool)
            self.assertIn(e["event"], ("ready", "action", "warning", "failure", "sample", "redacted"))
            if e["inferred"] or e["truncated"]:
                self.assertEqual(e["event"], "redacted")
        return page

    def press(self, run, button):
        self.assertIs(run.tap(button)["dispatched"], True)
        return node(run.call("tree"), "state")["label"]

    def emit(self, run):
        after = self.page(run)["next"]
        self.assertEqual(self.press(run, "emit"), "Emitted")

        def complete():
            # No ordering is promised between independent pipes. Each pipe
            # ends with its own fault marker, even at the highest threshold.
            entries = self.page(run, after)["entries"]
            return {("stdout", "action"), ("stderr", "failure")} <= {
                (e["source"], e["event"]) for e in entries if e["level"] == "fault"}

        until(complete)
        return self.page(run, after)["entries"]


class ConsoleEvents(ConsoleCase):
    def test_opt_in_invalid_requests_and_driving_grant(self):
        args = dict(self.inspect("console"), offline=True)
        for value in (None, True, 1, "", "ERROR", "verbose"):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(args, console_level=value), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        disabled = self.start()
        self.assertEqual(self.press(disabled, "emit"), "Emitted")
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.page(disabled)

        run = self.start("fault")
        for fields in ({"limit": 0}, {"limit": 65}, {"limit": True}, {"limit": 1.5},
                       {"after": -1}, {"after": None}, {"after": "1"}, {"raw": True}):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("console", fields)
        original = self.emit(run)
        for role in ("observer", "driver"):
            grant = run.manage("grant", args={"role": role})
            peer = Run(Client(CLI, grant["auth"]), run.target, self.root)
            try:
                if role == "observer":
                    with self.assertRaisesRegex(EngineError, "^denied$"):
                        self.page(peer)
                else:
                    self.assertEqual(self.page(peer)["entries"], original)
            finally:
                peer.disconnect()

    def test_public_tokens_private_text_and_level_filtering(self):
        # Expected order within each stream. The malformed public tokens
        # include a valid prefix followed by extra text and an embedded NUL.
        expected = {
            "stdout": [
                ("debug", "sample", False, False),
                ("info", "action", False, False),
                ("info", "redacted", True, False),
                ("warning", "warning", False, False),
                ("error", "redacted", False, False),
                ("warning", "redacted", False, False),
                ("fault", "redacted", False, False),
                ("error", "failure", False, False),
                ("fault", "redacted", False, False),  # exactly 1024 bytes
                ("fault", "redacted", False, True),   # 1025 bytes
                ("fault", "action", False, False),
            ],
            "stderr": [
                ("debug", "ready", False, False),
                ("error", "redacted", True, False),
                ("fault", "failure", False, False),
            ],
        }
        for level in ("debug", "warning"):
            with self.subTest(level=level):
                run = self.start(level)
                if level == "debug":
                    until(lambda: any(e["source"] == "stdout" and e["event"] == "ready"
                                      for e in self.page(run)["entries"]))
                entries = self.emit(run)
                for source, messages in expected.items():
                    wanted = [m for m in messages if LEVELS.index(m[0]) >= LEVELS.index(level)]
                    actual = [(e["level"], e["event"], e["inferred"], e["truncated"])
                              for e in entries if e["source"] == source]
                    # A framework can also print unmarked diagnostics around
                    # a tap. Only allow those outside the fixture's batch.
                    end = actual.index(wanted[-1]) + 1
                    self.assertEqual(actual[end-len(wanted):end], wanted)
                    self.assertTrue(all(m[2] for m in actual[:end-len(wanted)] + actual[end:]))
                for report in (run.manage("history"), run.manage("status")):
                    self.assertFalse(MARKER in json.dumps(report))
                for path in self.root.glob("registry.sqlite*"):
                    self.assertFalse(MARKER.encode() in path.read_bytes(), path.name)

    def test_partial_line_reconnect_isolation_and_relaunch(self):
        first = self.start("fault")
        sibling = self.start("fault")
        self.assertEqual(self.press(first, "split"), "Partial")
        until(lambda: self.page(first)["next"] == 1)
        snapshot = self.page(first)["entries"]
        self.assertEqual([e["event"] for e in snapshot], ["ready"])
        first.disconnect()
        self.assertEqual(self.page(first)["entries"], snapshot)
        self.assertEqual(self.press(first, "split"), "Completed")
        until(lambda: self.page(first, 1)["next"] == 2)
        self.assertEqual(self.page(first, 1)["entries"][0]["event"], "action")
        self.assertEqual(self.page(sibling)["entries"], [])
        fresh = self.start("fault", previous=first)
        page = self.page(fresh)
        self.assertEqual((page["oldest"], page["next"], page["entries"]), (0, 0, []))
        self.assertEqual(self.emit(fresh)[0]["id"], 1)
        disabled = self.start(previous=fresh)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.page(disabled)

    def test_burst_without_a_reader_and_non_consuming_pagination(self):
        run = self.start("fault")
        label = self.press(run, "burst")
        self.assertRegex(label, "^Sent [0-9]+$")
        sent = int(label.split()[1])
        self.assertGreater(sent, 256)
        until(lambda: self.page(run, limit=1)["overwritten"] == sent - 256)
        first = self.page(run, limit=1)
        self.assertEqual(first["oldest"], sent - 255)
        self.assertTrue(first["more"])
        cursor = 0
        for index in range(4):
            page = self.page(run, cursor)
            self.assertEqual((page["expired"], page["overwritten"]), (0, sent - 256))
            self.assertEqual(len(page["entries"]), 64)
            self.assertIs(page["more"], index < 3)
            self.assertTrue(all((e["source"], e["event"]) == ("stdout", "sample")
                                for e in page["entries"]))
            cursor = page["next"]
        self.assertEqual(cursor, sent)
        self.assertEqual(run.call("console")["entries"][0], first["entries"][0])
        for after in (cursor, cursor + 500, 2**64 - 1):
            page = self.page(run, after)
            self.assertEqual((page["entries"], page["more"], page["next"]), ([], False, after))
        self.assertEqual(self.press(run, "split"), "Partial")
        until(lambda: self.page(run, cursor)["next"] == cursor + 1)


class ConsoleExpiry(ConsoleCase):
    """Long-running test of the real retention interval with a renewed lease."""

    def test_idle_entries_expire_without_another_write(self):
        run = self.start("fault")
        entries = self.emit(run)
        self.assertEqual(len(entries), 5)
        start = time.monotonic()
        next_renewal = start
        while time.monotonic() - start < 70:
            if time.monotonic() >= next_renewal:
                run.manage("renew", ticket=self.client.reserve())
                next_renewal = time.monotonic() + 7
            elapsed = time.monotonic() - start
            page = self.page(run)
            if elapsed < 55:
                self.assertEqual(page["entries"], entries)
            if not page["entries"]:
                break
            time.sleep(8 if elapsed < 52 else 0.5)
        self.assertEqual((page["oldest"], page["next"], page["entries"]), (0, 0, []))
        self.assertEqual((page["expired"], page["overwritten"]), (len(entries), 0))
        self.assertEqual(self.press(run, "split"), "Partial")
        until(lambda: self.page(run)["oldest"] == len(entries) + 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
