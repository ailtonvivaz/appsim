"""Whole-document replacement through public control and ordinary UIKit editors."""
from contextlib import closing
import json
import sqlite3
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until
from pointer import contact, frame


class Fill(EngineCase):
    def start(self, fixture="fill"):
        args = dict(self.inspect(fixture), offline=True, history=True, language="en-US")
        self.ui = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertIn("fill", self.ui.call("hello")["commands"])
        self.revision = self.ui.call("tree")["geometry"]["revision"]

    def args(self, text):
        return dict(text=text, revision=self.revision)

    def send(self, text, run=None):
        run = run or self.ui
        ticket = run.client.reserve()
        receipt = run.call("fill", self.args(text), ticket)
        self.assertEqual(set(receipt), {"dispatched", "sequence"})
        self.assertIs(receipt["dispatched"], True)
        return ticket

    def reject(self, args, error, state="rejected", run=None):
        run = run or self.ui
        ticket = run.client.reserve()
        with self.assertRaisesRegex(EngineError, "^" + error + "$"):
            run.call("fill", args, ticket)
        receipt = run.client.manage("operation", ticket=ticket)
        self.assertEqual(receipt["state"], state)
        if state == "reserved":
            run.client.manage("cancel", ticket=ticket)
        else:
            self.assertEqual(receipt["result"], {"error": error})
        return ticket

    def tap(self, key):
        self.assertIs(self.ui.tap(key)["dispatched"], True)

    def metrics(self, **expected):
        snapshot = json.loads(node(self.ui.call("tree"), "metrics")["value"])
        self.assertEqual({key: snapshot[key] for key in expected}, expected)
        return snapshot

    def prepare(self, action):
        self.tap(action)
        # The initial sample is a, a two-unit emoji, then b. UIKit counts
        # selection and delegate ranges in UTF-16 units.
        self.metrics(focus="source", marked=False, selection=[1, 2], length=4,
                     inserts=0, deletes=0, checks=0, changes=0)

    def echo(self, expected):
        until(lambda: node(self.ui.call("tree"), "echo")["label"] == expected, timeout=3)

    def test_one_replacement_then_one_clear_and_no_delete_on_empty(self):
        self.start()
        self.prepare("partial")
        text = "Renée 👩🏽‍💻"
        length = len(text.encode("utf-16-le")) // 2
        ticket = self.send(text)
        after = self.metrics(inserts=1, deletes=0, checks=1, changes=1, length=length,
                             selection=[length, 0], range=[0, 4])
        self.ui.disconnect()
        self.assertEqual(self.ui.call("fill", self.args(text), ticket)["state"], "complete")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.ui.call("fill", self.args("different"), ticket)
        self.assertEqual(self.metrics(), after)
        self.send("")
        empty = self.metrics(inserts=1, deletes=1, checks=2, changes=2, length=0,
                             selection=[0, 0], range=[0, length])
        self.send("")
        self.assertEqual(self.metrics(), empty)
        self.send("again")
        self.metrics(inserts=2, deletes=1, checks=3, changes=3, length=5, range=[0, 0])

    def test_veto_and_focus_advance_are_application_decisions(self):
        self.start()
        self.prepare("veto")
        self.send("blocked")
        self.metrics(focus="source", length=4, checks=1, changes=0, range=[0, 4], inserts=0, deletes=0,
                     proposal="blocked", content="a📦b")
        self.send("")
        self.metrics(length=4, checks=2, changes=0, inserts=0, deletes=0, proposal="", content="a📦b")
        self.prepare("advance")
        self.send("whole edit")
        self.metrics(focus="receiver", inserts=1, checks=1, changes=1, length=10, receiverEvents=0)

    def test_formatting_delegate_can_apply_its_own_change_then_veto_the_default(self):
        self.start()
        self.prepare("format")
        ticket = self.send("ab-12")
        # The delegate writes the formatted text and sends its own change
        # event. Applying the proposal as well would overwrite that result.
        after = self.metrics(focus="source", range=[0, 4], proposal="ab-12", content="[AB-12]",
                             checks=1, changes=1, inserts=0, deletes=0)
        self.assertEqual(self.ui.call("fill", self.args("ab-12"), ticket)["state"], "complete")
        self.assertEqual(self.metrics(), after)

    def test_allowed_proposal_cannot_edit_a_different_responder_or_range(self):
        self.start()
        for action, focus, text in (("check_focus", "receiver", "pending"), ("check_range", "source", "")):
            with self.subTest(action=action):
                self.prepare(action)
                ticket = self.reject(self.args(text), "outcome_unknown", "unknown")
                after = self.metrics(focus=focus, checks=1, changes=0, range=[0, 4], proposal=text,
                                     content="a📦b", inserts=0, deletes=0, receiverEvents=0)
                if action == "check_range":
                    self.assertEqual(after["selection"], [0, 0])
                self.assertEqual(self.ui.call("fill", self.args(text), ticket)["state"], "unknown")
                self.assertEqual(self.metrics(), after)

    def test_multiline_delegate_receives_one_whole_replacement_or_veto(self):
        self.start()
        text = "A\n📦\nB"
        for mode in ("lines", "veto_lines"):
            with self.subTest(mode=mode):
                self.tap(mode)
                self.metrics(focus="notes", content="one\ntwo", selection=[1, 2], checks=0, changes=0)
                self.send(text)
                accepted = int(mode == "lines")
                self.metrics(focus="notes", range=[0, 7], checks=1, changes=accepted, proposal=text,
                             content=text if accepted else "one\ntwo", inserts=accepted, deletes=0)
                self.send("")
                self.metrics(focus="notes", range=[0, 6 if accepted else 7], checks=2,
                             changes=2 * accepted, proposal="", content="" if accepted else "one\ntwo",
                             inserts=accepted, deletes=accepted)

    def test_backspace_proposes_a_complete_character_in_utf16_units(self):
        self.start()
        for mode in ("partial", "lines"):
            for glyph in ("👩🏽‍💻", "e\u0301", "🇧🇷"):
                with self.subTest(mode=mode, glyph=glyph):
                    self.tap(mode)
                    self.send("A" + glyph)
                    units = len(glyph.encode("utf-16-le")) // 2
                    self.metrics(length=1 + units, checks=1, changes=1)
                    receipt = self.ui.call("key", {"key": "delete_backward", "revision": self.revision},
                                           self.client.reserve())
                    self.assertTrue(receipt["dispatched"])
                    self.metrics(content="A", range=[1, units], checks=2, changes=2,
                                 inserts=1, deletes=1, proposal="")

    def test_keyboard_typing_and_deletion_check_only_the_selected_grapheme(self):
        self.start()
        for action, replacement in (("keyboard", "x"), ("type", "👩🏽‍💻"),
                                    ("delete_backward", ""), ("backspace", "")):
            for mode in ("partial", "veto"):
                with self.subTest(action=action, mode=mode):
                    self.prepare(mode)
                    if action == "keyboard":
                        self.tap("appsim.keyboard.x")
                    elif action == "delete_backward":
                        args = {"revision": self.revision, "key": "delete_backward"}
                        self.assertIs(self.ui.call("key", args, self.client.reserve())["dispatched"], True)
                    else:
                        args = self.args(replacement or "\b")
                        self.assertIs(self.ui.call("type", args, self.client.reserve())["dispatched"], True)
                    allowed = mode == "partial"
                    self.metrics(focus="source", range=[1, 2], proposal=replacement,
                                 content="a" + replacement + "b" if allowed else "a📦b",
                                 checks=1, changes=int(allowed), inserts=int(allowed and bool(replacement)),
                                 deletes=int(allowed and not replacement))

    def test_changed_selection_or_focus_stops_before_any_edit_and_replay(self):
        self.start()
        for action, focus, text in (("redirect", "receiver", "must stay local"),
                                    ("collapse", "source", "")):
            with self.subTest(action=action):
                self.prepare(action)
                args = self.args(text)
                ticket = self.reject(args, "outcome_unknown", "unknown")
                after = self.metrics(focus=focus, inserts=0, deletes=0, checks=0, changes=0,
                                     receiverEvents=0, length=4)
                if action == "collapse":
                    self.assertEqual(after["selection"], [0, 0])
                self.ui.disconnect()
                self.assertEqual(self.ui.call("fill", args, ticket)["state"], "unknown")
                self.assertEqual(self.metrics(), after)

    def test_composition_conflict_preserves_marked_text_until_the_app_commits(self):
        self.start()
        self.tap("compose")
        marked = self.metrics(focus="source", marked=True)
        for text in ("outside", ""):
            self.reject(self.args(text), "conflict")
            self.assertEqual(self.metrics(), marked)
        self.tap("commit")
        self.metrics(focus="source", marked=False)
        self.send("ready")
        self.metrics(length=5, checks=1, changes=1, inserts=1)

    def test_key_input_without_selection_never_falls_back_to_typing_or_deletion(self):
        self.start()
        self.tap("generic")
        self.metrics(focus="tokens", tokenEvents=0)
        for text in ("ordinary", ""):
            self.reject(self.args(text), "unsupported")
        self.metrics(focus="tokens", tokenEvents=0, inserts=0, deletes=0, changes=0)
        # A real key reaches this responder, demonstrating that it is live.
        self.assertIs(self.ui.call("type", self.args("x"), self.client.reserve())["dispatched"], True)
        self.metrics(focus="tokens", tokenEvents=1)

    def test_only_the_text_view_accepts_literal_line_breaks_and_masks_are_respected(self):
        self.start("editing")
        self.tap("prefilled")
        self.reject(self.args("first\nlast"), "invalid_request")
        self.echo("unchanged")
        self.send("Café 👩🏽‍💻")
        self.echo("Café 👩🏽‍💻")
        self.tap("mask")
        self.send("x9876/54")
        self.echo("987-654")
        self.tap("notes")
        self.send("first\n\nlast\n")
        self.echo("first↵↵last↵")
        self.send("new\nvalue")
        self.echo("new↵value")
        self.send("")
        self.echo("empty")
        self.assertEqual(node(self.ui.call("tree"), "callbacks")["label"], "returns 0 submits 0")
        self.assertTrue(self.ui.call("look")["keyboardUp"])

    def test_secure_input_never_reaches_the_tree_receipts_history_or_clipboard(self):
        self.start("editing")
        self.ui.call("set_clipboard", {"text": "unchanged"}, self.client.reserve())
        self.tap("secret")
        marker = "private-fill-canary"
        ticket = self.send(marker)
        self.echo(f"private {len(marker)}")
        tree = self.ui.call("tree")
        self.assertIs(node(tree, "secret")["secure"], True)
        self.assertNotIn("value", node(tree, "secret"))
        self.send("")
        self.echo("private 0")
        self.ui.disconnect()
        replay = self.ui.call("fill", self.args(marker), ticket)
        self.assertEqual(replay["state"], "complete")
        self.echo("private 0")
        self.assertEqual(self.ui.call("clipboard")["text"], "unchanged")
        records = [tree, replay, self.client.manage("operation", ticket=ticket),
                   self.ui.manage("history"), self.ui.manage("status")]
        self.assertFalse(marker in json.dumps(records), "private input echoed")
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            self.assertFalse(any(marker in row for row in db.iterdump()), "private input persisted")

    def test_argument_bounds_roles_and_geometry_are_checked_before_selection(self):
        self.start()
        valid = self.args("value")
        for text in ("value", ""):
            self.reject(self.args(text), "no_focus")
        self.prepare("partial")
        before = self.metrics()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            self.ui.call("fill", valid)
        for args in ({"text": ""}, {"revision": self.revision}, dict(valid, text=False),
                     dict(valid, revision=True), dict(valid, revision=1.5), dict(valid, extra=1)):
            self.reject(args, "invalid_request", "reserved")
        for char in ("\0", "\b", "\t", "\r", "\x1f", "\x7f", "\x80", "\x9f", "\u2028", "\u2029"):
            self.reject(self.args("a" + char + "b"), "invalid_request", "reserved")
        limit = "é" * 256
        self.reject(self.args(limit + "!"), "invalid_request", "reserved")
        self.reject(self.args("\n"), "invalid_request")
        self.reject(dict(valid, revision=self.revision + 1), "stale_geometry")
        for role in ("observer", "driver"):
            grant = self.ui.manage("grant", args={"role": role})
            peer = Run(Client(CLI, grant["auth"]), self.ui.target, self.root)
            try:
                if role == "observer":
                    self.reject(valid, "denied", "reserved", peer)
                    self.assertEqual(self.metrics(), before)
                else:
                    self.send(limit, peer)
                    self.metrics(inserts=1, checks=1, changes=1, length=256, range=[0, 4])
            finally:
                peer.disconnect()

    def test_active_contact_rejects_fill_without_altering_the_selection(self):
        self.start()
        self.prepare("partial")
        point = contact(self.ui, "partial")
        before = self.metrics()
        self.ui.call("pointer", frame(point, "begin"), self.client.reserve())
        try:
            self.reject(self.args("during contact"), "conflict")
        finally:
            self.ui.call("pointer", frame(point, "cancel"), self.client.reserve())
        self.assertEqual(self.metrics(), before)
        self.send("after")
        self.metrics(inserts=1, changes=1, length=5)


if __name__ == "__main__":
    unittest.main(verbosity=2)
