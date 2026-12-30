"""Opt-in observation of app announcements, independent of screen reader settings."""
from contextlib import ExitStack
import json
import time
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


PLAIN = "Sample chime · one"
STYLED = "Tone café"
SWIFT = "Swift notice"
DELAYED = "Later signal"
BURST = ["First pulse", "First pulse", "Last pulse"]


class AnnouncementCase(EngineCase):
    def start(self, capture=None, previous=None):
        args = dict(self.inspect("announcements"), history=True, offline=True)
        if capture is not None:
            args["capture_announcements"] = capture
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
        self.assertTrue(hello["offline"])
        if capture:
            self.assertIs(hello["capture_announcements"], True)
            self.assertEqual(hello["commands"].count("announcements"), 1)
        else:
            self.assertNotIn("capture_announcements", hello)
            self.assertNotIn("announcements", hello["commands"])
        return run

    def page(self, run, **args):
        after, limit = args.get("after", 0), args.get("limit", 16)
        page = run.call("announcements", args)
        self.assertEqual(set(page), {"sequence", "partial", "oldest", "next", "more",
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
        self.assertIs(type(entries), list)
        self.assertLessEqual(len(entries), limit)
        if page["more"]:
            self.assertEqual(len(entries), limit)
        first = max(after + 1, page["oldest"])
        self.assertEqual(page["next"], entries[-1]["id"] if entries else after)
        elapsed = 0
        for index, item in enumerate(entries, first):
            self.assertEqual(set(item), {"id", "elapsed_ms", "text", "truncated"})
            self.assertIs(type(item["id"]), int)
            self.assertEqual(item["id"], index)
            self.assertIs(type(item["elapsed_ms"]), int)
            self.assertGreaterEqual(item["elapsed_ms"], elapsed)
            elapsed = item["elapsed_ms"]
            self.assertIs(type(item["truncated"]), bool)
            self.assertIs(type(item["text"]), str)
            self.assertTrue(0 < len(item["text"].encode("utf-8")) <= 512)
            self.assertNotIn("\0", item["text"])
        return page

    def press(self, run, action):
        ticket = self.client.reserve()
        self.assertIs(run.tap(action, ticket)["dispatched"], True)
        if action == "delayed":
            until(lambda: node(run.call("tree"), "state")["label"] == "delayed", timeout=4)
        else:
            self.assertEqual(node(run.call("tree"), "state")["label"], action)
        return ticket

    def check_empty(self, run):
        page = self.page(run)
        self.assertEqual((page["oldest"], page["next"], page["entries"]), (0, 0, []))
        self.assertEqual((page["overwritten"], page["expired"], page["more"]), (0, 0, False))


class Announcements(AnnouncementCase):
    def test_disabled_and_invalid_requests(self):
        args = dict(self.inspect("announcements"), offline=True)
        for value in (None, 0, 1, "true", [], {}):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(args, capture_announcements=value), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        for capture in (None, False):
            disabled = self.start(capture)
            self.press(disabled, "instant")
            with self.assertRaisesRegex(EngineError, "^unsupported$"):
                self.page(disabled)

        active = self.start(True)
        for fields in ({"limit": 0}, {"limit": 17}, {"limit": True}, {"limit": 1.5},
                       {"limit": None}, {"after": -1}, {"after": None}, {"after": "1"},
                       {"after": False}, {"after": 1.5}, {"level": "info"}):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                active.call("announcements", fields)
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            active.call("announcements", {}, ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.client.manage("cancel", ticket=ticket)
        self.check_empty(active)

    def test_only_posts_are_observed_once_and_never_persisted(self):
        run = self.start(True)
        for action in ("quiet", "create", "layout", "invalid"):
            self.press(run, action)
            self.check_empty(run)
        tickets = [self.press(run, action) for action in ("instant", "styled", "swift", "swift", "delayed")]
        events = self.page(run)["entries"]
        self.assertEqual([e["text"] for e in events], [PLAIN, STYLED, SWIFT, SWIFT, DELAYED])
        self.assertFalse(any(e["truncated"] for e in events))
        self.assertGreaterEqual(events[-1]["elapsed_ms"] - events[-2]["elapsed_ms"], 800)
        # Replaying a completed interaction must not post again.
        self.assertEqual(run.tap("instant", tickets[0])["state"], "complete")
        self.assertEqual(self.page(run)["entries"], events)

        reports = [run.call("tree"), run.manage("status"), run.manage("history"), self.client.manage("list")]
        reports.extend(self.client.manage("operation", ticket=t) for t in tickets)
        serialized = json.dumps(reports, ensure_ascii=False)
        needles = (PLAIN, STYLED, SWIFT, DELAYED, "Attribute sentinel")
        self.assertFalse(any(s in serialized for s in needles), "announcement in a public receipt")
        for path in self.root.glob("registry.sqlite*"):
            stored = path.read_bytes()
            self.assertFalse(any(s.encode() in stored or json.dumps(s)[1:-1].encode() in stored
                                 for s in needles), "announcement persisted in registry")

    def test_byte_limit_preserves_complete_unicode_scalars(self):
        run = self.start(True)
        self.press(run, "bytes")
        events = self.page(run)["entries"]
        self.assertEqual([(e["text"], e["truncated"]) for e in events], [
            ("é" * 254 + "🌐", False), ("v" * 509, True), ("j" * 512, True)])

    def test_driver_cursors_are_independent_and_observer_cannot_read(self):
        run = self.start(True)
        self.press(run, "burst")
        with ExitStack() as scope:
            def peer(role):
                auth = run.manage("grant", args={"role": role})["auth"]
                reader = Run(Client(CLI, auth), run.target, self.root)
                scope.callback(reader.disconnect)
                return reader

            observer, driver = peer("observer"), peer("driver")
            with self.assertRaisesRegex(EngineError, "^denied$"):
                self.page(observer)
            self.assertNotIn(BURST[0], json.dumps(observer.call("tree")))
            first = self.page(run, limit=1)
            other = self.page(driver, after=0, limit=2)
            self.assertTrue(first["more"] and other["more"])
            self.assertEqual(first["entries"], other["entries"][:1])
            tail = self.page(run, after=first["next"])
            self.assertFalse(tail["more"])
            self.assertEqual(self.page(driver, after=other["next"])["entries"], tail["entries"][1:])
            events = first["entries"] + tail["entries"]
            self.assertEqual([e["text"] for e in events], BURST)
            self.assertEqual([e["id"] for e in events], [1, 2, 3])
            self.assertEqual(self.page(driver)["entries"], events)

    def test_overflow_and_non_consuming_pages(self):
        run = self.start(True)
        self.press(run, "flood")
        first = self.page(run)
        self.assertEqual((first["oldest"], first["overwritten"], first["expired"]), (9, 8, 0))
        self.assertEqual((len(first["entries"]), first["next"], first["more"]), (16, 24, True))
        self.assertEqual(self.page(run, after=2, limit=16)["entries"], first["entries"])
        events = list(first["entries"])
        page = first
        for more in (True, True, False):
            page = self.page(run, after=page["next"], limit=16)
            self.assertIs(page["more"], more)
            events.extend(page["entries"])
        self.assertEqual([e["text"] for e in events], [f"Sequence {i}" for i in range(9, 73)])
        for cursor in (72, 702, 2**64 - 1):
            page = self.page(run, after=cursor)
            self.assertEqual((page["entries"], page["next"], page["more"]), ([], cursor, False))
        self.assertEqual(self.page(run)["entries"], first["entries"])

    def test_reconnect_isolation_and_new_generation_opt_in(self):
        first, sibling = self.start(True), self.start(True)
        self.press(first, "instant")
        original = self.page(first)["entries"]
        self.assertEqual([e["text"] for e in original], [PLAIN])
        first.disconnect()
        self.assertEqual(self.page(first)["entries"], original)
        self.check_empty(sibling)
        fresh = self.start(True, previous=first)
        self.check_empty(fresh)
        self.press(fresh, "styled")
        event, = self.page(fresh)["entries"]
        self.assertEqual((event["id"], event["text"]), (1, STYLED))
        disabled = self.start(previous=fresh)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.page(disabled)
        self.check_empty(sibling)


class AnnouncementExpiry(AnnouncementCase):
    """Exercise the actual 60-second retention window without a second post."""

    def test_idle_expiry_preserves_the_next_identifier(self):
        run = self.start(True)
        self.press(run, "burst")
        original = self.page(run)["entries"]
        self.assertEqual(len(original), 3)
        started = time.monotonic()
        while True:
            run.manage("renew", ticket=self.client.reserve())
            elapsed = time.monotonic() - started
            page = self.page(run)
            if elapsed < 55:
                self.assertEqual(page["entries"], original)
            if not page["entries"] or elapsed >= 70:
                break
            time.sleep(7 if elapsed < 52 else 1)
        self.assertEqual((page["oldest"], page["next"], page["entries"]), (0, 0, []))
        self.assertEqual((page["expired"], page["overwritten"]), (3, 0))
        self.press(run, "instant")
        event, = self.page(run)["entries"]
        self.assertEqual((event["id"], event["text"]), (4, PLAIN))


if __name__ == "__main__":
    unittest.main(verbosity=2)
