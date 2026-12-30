"""Check Portuguese keyboard traits against an independent UIKit editor."""
from contextlib import closing
import json
import sqlite3
import unittest

from lifecycle import EngineCase, center, node, until
from visual_pairs import decode


KEY = "appsim.keyboard."


def different_pixels(before, after):
    return sum(max(abs(a - b) for a, b in zip(left, right)) > 20
               for left, right in zip(before, after))


class KeyboardTraits(EngineCase):
    def setUp(self):
        super().setUp()
        args = dict(self.inspect("keyboard-traits"), offline=True, history=True, language="pt-BR")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.ui = self.track(target).ready()
        self.revision = self.ui.call("tree")["geometry"]["revision"]

    def send(self, command, **args):
        ticket = self.client.reserve()
        result = self.ui.call(command, dict(args, revision=self.revision), ticket)
        self.assertIs(result["dispatched"], True)
        return ticket

    def focus(self, field):
        self.assertIs(self.ui.tap(field)["dispatched"], True)
        until(lambda: self.ui.call("look")["keyboardUp"], timeout=3)
        self.assertIs(self.ui.call("settle", {"quiet_ms": 150})["stable"], True)

    def tap(self, *keys):
        for key in keys:
            self.assertIs(self.ui.tap(KEY + key)["dispatched"], True)

    def state(self, field, text="", *, submits=0, breaks=0, edits=None, shift=False, locked=False):
        tree = self.ui.call("tree")
        self.assertFalse(tree["partial"])
        report = json.loads(node(tree, "metrics")["value"])
        self.assertEqual(report["focus"], field)
        if field == "secret":
            # Pass only the expected length to this helper for secure fields.
            self.assertFalse("text" in report, "secure editor echoed text")
            self.assertIs(node(tree, field)["secure"], True)
            self.assertFalse("value" in node(tree, field), "secure value exposed")
            length = text
        else:
            self.assertEqual(report["text"], text)
            length = len(text.encode("utf-16-le")) // 2
        self.assertEqual(report["length"], length)
        self.assertEqual((report["returns"], report["submits"]), (submits, submits))
        self.assertEqual(report["breaks"], breaks)
        if edits is not None:
            self.assertEqual(report["edits"], edits)
        enter = node(tree, KEY + "return")
        self.assertEqual(enter["label"], "buscar" if field == "search" else "retorno")
        disabled = not length and field in ("search", "notes", "secret")
        self.assertIs(enter.get("disabled", False), disabled)
        modifier = node(tree, KEY + "shift")
        self.assertEqual(modifier["label"], "maiúsculas")
        self.assertIs(modifier.get("selected", False), shift or locked)
        self.assertIs(modifier.get("value") == "locked", locked)
        self.assertEqual(node(tree, KEY + "a")["label"], "A" if shift or locked else "a")
        return tree

    def return_pixels(self, frame):
        self.assertIs(self.ui.call("settle", {"quiet_ms": 200})["stable"], True)
        current = self.ui.call("tree")
        self.assertEqual(node(current, KEY + "return")["frame"], frame)
        shot = self.ui.call("shot", {"scale": 1})
        self.assertEqual(shot["geometry"]["revision"], self.revision)
        geometry = current["geometry"]
        _, rows = decode(shot["data"], geometry["width"], geometry["height"], "srgb")
        x, y, width, height = frame
        # Keep both ink and key face, excluding the rounded border and shadow.
        return [tuple(row[4*i:4*i+3]) for j, row in enumerate(rows) if y + 7 <= j < y + height - 7
                for i in range(x + 7, x + width - 7)]

    def test_automatic_search_return_changes_paint_and_dispatches_only_when_enabled(self):
        self.focus("search")
        empty = self.state("search", edits=0)
        frame = node(empty, KEY + "return")["frame"]
        disabled = self.return_pixels(frame)
        self.tap("return")
        self.send("key", key="return")
        self.state("search", edits=0)

        self.send("type", text="x")
        self.state("search", "x", edits=1)
        active = self.return_pixels(frame)
        self.assertGreater(different_pixels(disabled, active), 50)
        self.tap("return")
        self.state("search", "x", submits=1, edits=1)
        self.send("key", key="return")
        self.state("search", "x", submits=2, edits=1)
        self.send("key", key="delete_backward")
        self.state("search", submits=2, edits=2)
        self.assertLessEqual(different_pixels(disabled, self.return_pixels(frame)), 5)

        self.send("fill", text="linha")
        self.state("search", "linha", submits=2)
        self.send("fill", text="")
        self.state("search", submits=2)
        self.tap("a")
        self.state("search", "a", submits=2)
        self.tap("delete", "return")
        self.state("search", submits=2)

    def test_notes_return_and_shift_follow_sentence_boundaries(self):
        self.focus("notes")
        self.state("notes", shift=True, edits=0)
        self.tap("return")
        self.send("key", key="return")
        self.state("notes", shift=True, edits=0)
        self.tap("a", "b", "space", "c")
        text = "Ab c"
        self.state("notes", text)
        for punctuation, letter in ((".", "d"), ("?", "e"), ("!", "f")):
            self.send("type", text=punctuation)
            text += punctuation
            self.state("notes", text)
            self.tap("space")
            self.state("notes", text + " ", shift=True)
            self.tap(letter)
            text += " " + letter.upper()
            self.state("notes", text)
        self.tap("return")
        self.state("notes", text + "\n", breaks=1, shift=True)
        self.tap("g")
        self.send("key", key="return")
        self.state("notes", text + "\nG\n", breaks=2, shift=True)
        self.tap("h")
        self.state("notes", text + "\nG\nH", breaks=2)
        self.send("key", key="select_all")
        self.send("key", key="delete_backward")
        self.state("notes", breaks=2, shift=True)
        self.send("fill", text="mais! ")
        self.state("notes", "mais! ", breaks=2, shift=True)
        self.tap("delete")
        self.state("notes", "mais!", breaks=2)

    def test_double_tap_locks_and_one_tap_unlocks_without_latching_single_shift(self):
        self.focus("plain")
        tree = self.state("plain")
        x, y = center(node(tree, KEY + "shift"))
        self.send("double_tap", x=x, y=y)
        self.state("plain", locked=True)
        self.tap("a", "b", "c")
        self.state("plain", "ABC", locked=True, edits=3)
        self.tap("shift")
        self.state("plain", "ABC")
        self.tap("d", "shift")
        self.state("plain", "ABCd", shift=True)
        self.tap("e", "f")
        self.state("plain", "ABCdEf", edits=6)

    def test_two_contacts_lock_but_slow_taps_and_focus_handoffs_do_not(self):
        self.focus("plain")
        self.tap("shift")
        self.state("plain", shift=True)
        self.assertIs(self.ui.call("settle", {"quiet_ms": 440})["stable"], True)
        self.tap("shift")
        self.state("plain")
        self.tap("m")
        tree = self.state("plain", "m")
        x, y = center(node(tree, KEY + "shift"))
        args = dict(revision=self.revision, x=x, y=y)
        # Reserve both before the first touch, keeping process startup out of the interval.
        tickets = [self.client.reserve(), self.client.reserve()]
        for ticket in tickets:
            self.assertIs(self.ui.call("touch", args, ticket)["dispatched"], True)
        self.tap("a", "b")
        self.state("plain", "mAB", locked=True)
        self.focus("ascii")
        self.state("ascii")
        self.tap("e")
        self.state("ascii", "e")
        self.send("double_tap", x=x, y=y)
        self.tap("c", "e")
        self.state("ascii", "eCE", locked=True)
        self.focus("plain")
        self.state("plain", "mAB")

    def test_secure_return_state_uses_presence_without_echoing_document_contents(self):
        self.focus("secret")
        self.state("secret", 0, edits=0)
        self.tap("return")
        self.send("key", key="return")
        self.state("secret", 0, edits=0)
        marker = "synthetic-keyboard-47"
        ticket = self.send("type", text=marker)
        tree = self.state("secret", len(marker))
        self.send("key", key="return")
        self.state("secret", len(marker), submits=1)
        self.send("fill", text="")
        self.state("secret", 0, submits=1)
        self.focus("ascii")
        clear = self.state("ascii", submits=1)
        observations = [tree, clear, self.ui.manage("history"), self.ui.manage("status"),
                        self.client.manage("operation", ticket=ticket)]
        self.assertFalse(marker in json.dumps(observations), "secure input echoed")
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            self.assertFalse(any(marker in row for row in db.iterdump()), "secure input persisted")


if __name__ == "__main__":
    unittest.main(verbosity=2)
