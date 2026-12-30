"""Observe selection and clipboard keys through ordinary UIKit editing delegates."""
from contextlib import closing
import json
import sqlite3
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


KEYS = ("copy", "cut", "paste", "move_left", "move_right", "select_left", "select_right")


def units(text):
    return len(text.encode("utf-16-le")) // 2


class Selection(EngineCase):
    def editor(self, fixture="fill"):
        args = dict(self.inspect(fixture), offline=True, history=True, language="en-US")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        return self.track(target).ready()

    def start(self, fixture="fill"):
        self.ui = self.editor(fixture)
        self.revision = self.ui.call("geometry")["geometry"]["revision"]
        self.assertTrue({"key", "clipboard", "set_clipboard"} <= set(self.ui.call("hello")["commands"]))

    def tap(self, name):
        self.assertIs(self.ui.tap(name)["dispatched"], True)

    def metrics(self, **expected):
        data = json.loads(node(self.ui.call("tree"), "metrics")["value"])
        for key, value in expected.items():
            self.assertEqual(data[key], value, key)
        return data

    def send(self, command, run=None, **args):
        run = run or self.ui
        ticket = run.client.reserve()
        reply = run.call(command, args, ticket)
        self.assertEqual(set(reply), {"dispatched", "sequence"})
        self.assertIs(reply["dispatched"], True)
        self.assertGreater(reply["sequence"], 0)
        return ticket

    def key(self, name, run=None):
        return self.send("key", run, key=name, revision=self.revision)

    def reject(self, name, error, run=None, **changes):
        run = run or self.ui
        ticket = run.client.reserve()
        args = dict({"key": name, "revision": self.revision}, **changes)
        with self.assertRaisesRegex(EngineError, "^" + error + "$"):
            run.call("key", args, ticket)
        receipt = run.client.manage("operation", ticket=ticket)
        if error == "denied":
            self.assertEqual(receipt["state"], "reserved")
            run.client.manage("cancel", ticket=ticket)
        elif error == "outcome_unknown":
            self.assertEqual(receipt["state"], "unknown")
        else:
            self.assertEqual(receipt["state"], "rejected")
            self.assertEqual(receipt["result"], {"error": error})
        return ticket

    def replay(self, name, ticket):
        self.ui.disconnect()
        reply = self.ui.call("key", dict(key=name, revision=self.revision), ticket)
        self.assertEqual(reply["state"], "complete")

    def redacted(self, markers, tickets, extra=()):
        responses = [self.ui.manage("status"), self.ui.manage("history"), *extra]
        responses.extend(self.client.manage("operation", ticket=ticket) for ticket in tickets)
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            dump = "\n".join(db.iterdump())
        for text in markers:
            self.assertFalse(text in json.dumps(responses) or text in dump, "editing payload leaked")

    def test_arrows_cross_one_grapheme_and_shift_can_reverse_its_selection(self):
        self.start()
        glyphs = ("A", "👩🏽‍💻", "e\u0301", "🇧🇷", "Z")
        text = "".join(glyphs)
        edges = [units("".join(glyphs[:i])) for i in range(len(glyphs) + 1)]
        for mode in ("partial", "lines"):
            with self.subTest(mode=mode):
                self.tap(mode)
                self.send("fill", text=text, revision=self.revision)
                self.metrics(selection=[edges[-1], 0], content=text)
                for key, offsets in (("move_left", [*reversed(edges[:-1]), 0]),
                                     ("move_right", edges[1:] + [edges[-1]])):
                    for offset in offsets:
                        self.key(key)
                        self.metrics(selection=[offset, 0])

                # Reverse direction, shrink to the anchor and extend past it.
                # Unmodified arrows collapse to the corresponding edge.
                for key, left, right in (
                    ("select_left", 4, 5), ("select_left", 3, 5), ("select_right", 4, 5),
                    ("move_left", 4, 4), ("select_left", 3, 4), ("select_right", 4, 4),
                    ("select_right", 4, 5), ("select_left", 4, 4), ("move_left", 3, 3),
                    ("select_left", 2, 3), ("select_left", 1, 3), ("move_left", 1, 1),
                    ("select_right", 1, 2), ("select_right", 1, 3), ("select_left", 1, 2),
                    ("move_right", 2, 2),
                ):
                    self.key(key)
                    self.metrics(selection=[edges[left], edges[right] - edges[left]])
                self.metrics(content=text, checks=1, changes=1, inserts=1, deletes=0)

    def test_right_to_left_carets_stop_at_visual_edges_and_keep_combining_marks(self):
        self.start()
        for mode, text, first in (("partial", "אבג", "א"), ("lines", "اَت", "اَ")):
            with self.subTest(mode=mode):
                self.tap(mode)
                self.send("fill", text=text, revision=self.revision)
                end, step = units(text), units(first)
                self.metrics(selection=[end, 0], content=text)
                self.key("move_left")
                self.metrics(selection=[end, 0])
                for offset in range(end - 1, step - 1, -1):
                    self.key("move_right")
                    self.metrics(selection=[offset, 0])
                for _ in range(2):
                    self.key("move_right")
                    self.metrics(selection=[0, 0])
                self.key("select_left")
                self.metrics(selection=[0, step])
                self.key("copy")
                self.assertEqual(self.ui.call("clipboard")["text"], first)
                self.key("select_right")
                self.metrics(selection=[0, 0])
                for key, offset in (("move_left", end), ("move_right", 0)):
                    self.key("select_all")
                    self.key(key)
                    self.metrics(selection=[offset, 0], content=text)
                self.metrics(checks=1, changes=1, inserts=1, deletes=0)

    def test_copy_cut_paste_are_local_empty_operations_are_inert_and_replays_are_exact(self):
        self.start()
        sibling = self.editor()
        self.send("set_clipboard", sibling, text="independent")
        self.tap("partial")
        before = self.metrics(content="a📦b", selection=[1, 2])
        copied = self.key("copy")
        self.assertEqual(self.ui.call("clipboard")["text"], "📦")
        self.assertEqual(self.metrics(), before)
        self.send("set_clipboard", text="preserved")
        self.replay("copy", copied)
        self.assertEqual(self.ui.call("clipboard")["text"], "preserved")
        cut = self.key("cut")
        self.assertEqual(self.ui.call("clipboard")["text"], "📦")
        after = self.metrics(content="ab", selection=[1, 0], range=[1, 2], proposal="",
                             checks=1, changes=1, deletes=0, replacements=1, inserts=0)
        marker = "local-selection-551"
        write = self.send("set_clipboard", text=marker)
        self.key("select_right")
        selected = self.metrics(selection=[1, 1])
        self.replay("cut", cut)
        self.assertEqual(self.metrics(), selected)
        self.key("move_left")
        for key in ("copy", "cut"):
            self.key(key)
            self.assertEqual(self.metrics(), after)
            self.assertEqual(self.ui.call("clipboard")["text"], marker)

        pasted = self.key("paste")
        result = self.metrics(content="a" + marker + "b", proposal=marker, range=[1, 0],
                              checks=2, changes=2, inserts=1, deletes=0, replacements=1)
        self.send("set_clipboard", text="replacement")
        self.replay("paste", pasted)
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.ui.call("key", dict(key="cut", revision=self.revision), pasted)
        self.assertEqual(self.metrics(), result)
        self.assertEqual(sibling.call("clipboard")["text"], "independent")
        self.key("select_all")
        self.send("set_clipboard", text="")
        selected = self.metrics(selection=[0, len(marker) + 2])
        self.key("paste")
        self.assertEqual(self.metrics(), selected)
        self.redacted([marker], [write, copied, cut, pasted])

    def test_cut_removes_only_the_selected_word_and_paste_restores_spacing(self):
        self.start()
        for mode in ("partial", "lines"):
            for prefix, word in (("São ", "Paulo"), ("one  ", "two"), ("one ", "📦")):
                with self.subTest(mode=mode, word=word):
                    self.tap(mode)
                    self.send("fill", text=prefix + word, revision=self.revision)
                    before = self.metrics(content=prefix + word)
                    for _ in word:
                        self.key("select_left")
                    selected = [units(prefix), units(word)]
                    self.metrics(selection=selected)
                    cut = self.key("cut")
                    self.assertEqual(self.ui.call("clipboard")["text"], word)
                    after = self.metrics(content=prefix, selection=[units(prefix), 0], proposal="",
                                         range=selected, deletes=0, replacements=before["replacements"] + 1,
                                         checks=before["checks"] + 1, changes=before["changes"] + 1)
                    self.replay("cut", cut)
                    self.assertEqual(self.metrics(), after)
                    self.key("paste")
                    self.metrics(content=prefix + word, selection=[units(prefix + word), 0],
                                 checks=after["checks"] + 1, changes=after["changes"] + 1)

    def test_paste_proposes_one_replacement_and_respects_veto_and_app_formatting(self):
        self.start()
        self.send("set_clipboard", text="ab-12")
        self.tap("veto")
        self.key("paste")
        self.metrics(range=[1, 2], proposal="ab-12", checks=1, changes=0, content="a📦b",
                     inserts=0, deletes=0, selection=[1, 2])
        self.key("cut")
        self.metrics(range=[1, 2], proposal="", checks=2, changes=0, content="a📦b", deletes=0)
        self.assertEqual(self.ui.call("clipboard")["text"], "ab-12")
        self.tap("format")
        self.key("paste")
        self.metrics(range=[1, 2], proposal="ab-12", content="[AB-12]", checks=1,
                     changes=1, inserts=0, deletes=0)

        multiline = "A\n📦\nB"
        self.send("set_clipboard", text=multiline)
        self.tap("partial")
        self.reject("paste", "invalid_request")
        self.metrics(content="a📦b", checks=0, changes=0, selection=[1, 2])
        for mode in ("lines", "veto_lines"):
            self.tap(mode)
            self.key("paste")
            accepted = mode == "lines"
            self.metrics(range=[1, 2], proposal=multiline, checks=1, changes=int(accepted),
                         content="o" + multiline + "\ntwo" if accepted else "one\ntwo",
                         inserts=int(accepted), deletes=0)

    def test_control_characters_and_marked_composition_never_mutate_the_selection(self):
        self.start()
        for mode in ("partial", "lines"):
            self.tap(mode)
            before = self.metrics()
            for text in ("a\tb", "a\rb", "a\bb", "a\x1bb"):
                self.send("set_clipboard", text=text)
                self.reject("paste", "invalid_request")
                self.assertEqual(self.metrics(), before)
        self.send("set_clipboard", text="unchanged")
        self.tap("compose")
        marked = self.metrics(marked=True)
        for key in KEYS:
            self.reject(key, "conflict")
            self.assertEqual(self.metrics(), marked)
        self.tap("commit")
        self.tap("generic")
        for key in KEYS:
            self.reject(key, "unsupported")
        self.metrics(focus="tokens", tokenEvents=0)
        self.assertEqual(self.ui.call("clipboard")["text"], "unchanged")

    def test_delegate_focus_or_range_changes_never_redirect_a_cut_or_paste(self):
        self.start()
        self.send("set_clipboard", text="pending")
        for mode, focus in (("check_focus", "receiver"), ("check_range", "source")):
            for key in ("cut", "paste"):
                with self.subTest(mode=mode, key=key):
                    self.tap(mode)
                    ticket = self.reject(key, "outcome_unknown")
                    after = self.metrics(focus=focus, content="a📦b", range=[1, 2],
                                         checks=1, changes=0, inserts=0, deletes=0, receiverEvents=0)
                    self.assertEqual(self.ui.call("clipboard")["text"], "pending")
                    replay = self.ui.call("key", dict(key=key, revision=self.revision), ticket)
                    self.assertEqual(replay["state"], "unknown")
                    self.assertEqual(self.metrics(), after)

    def test_secure_copy_and_cut_refuse_to_export_and_masked_paste_stays_app_owned(self):
        self.start("editing")
        self.tap("mask")
        self.key("select_all")
        self.send("set_clipboard", text="a9b8c7654")
        self.key("paste")
        until(lambda: node(self.ui.call("tree"), "echo")["label"] == "987-654")
        self.tap("secret")
        marker, replacement = "secure-selection-701", "new-secret-302"
        tickets = [self.send("fill", text=marker, revision=self.revision),
                   self.send("set_clipboard", text=replacement), self.key("select_all")]
        for key in ("copy", "cut"):
            tickets.append(self.reject(key, "unsupported"))
            self.assertTrue(self.ui.call("clipboard")["text"] == replacement, "secure export changed the board")
        before = self.ui.call("tree")
        tickets.append(self.key("paste"))
        after = self.ui.call("tree")
        for tree, size in ((before, len(marker)), (after, len(replacement))):
            secret = node(tree, "secret")
            self.assertIs(secret["secure"], True)
            self.assertFalse("value" in secret, "secure value exposed")
            self.assertEqual(node(tree, "echo")["label"], f"private {size}")
        self.redacted([marker, replacement], tickets, [before, after])

    def test_utf8_limit_is_inclusive_and_rejected_cut_keeps_both_documents(self):
        self.start()
        self.tap("partial")
        self.key("select_all")
        block = "界" * 2730 + "az"
        self.assertEqual(len(block.encode()), 8192)
        self.send("set_clipboard", text=block)
        self.key("paste")
        self.metrics(content=block, checks=1, inserts=1)
        self.key("select_all")
        self.send("set_clipboard", text="earlier")
        self.key("copy")
        self.assertEqual(self.ui.call("clipboard")["text"], block)
        self.key("cut")
        self.metrics(content="", deletes=0, replacements=1)
        self.key("paste")
        self.send("type", text="z", revision=self.revision)
        self.key("select_all")
        prior = self.metrics(content=block + "z", selection=[0, units(block) + 1])
        self.send("set_clipboard", text="previous")
        for key in ("copy", "cut"):
            self.reject(key, "oversize")
            self.assertEqual(self.ui.call("clipboard")["text"], "previous")
            self.assertEqual(self.metrics(), prior)

    def test_focus_geometry_ticket_and_driver_authorization_apply_to_each_key(self):
        self.start()
        for key in KEYS:
            self.reject(key, "no_focus")
        self.tap("partial")
        initial = self.metrics()

        def peer(role):
            grant = self.ui.manage("grant", args={"role": role})
            return Run(Client(CLI, grant["auth"]), self.ui.target, self.root)

        observer, driver = peer("observer"), peer("driver")
        try:
            for key in KEYS:
                with self.subTest(key=key):
                    with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                        self.ui.call("key", dict(key=key, revision=self.revision))
                    self.reject(key, "stale_geometry", revision=self.revision + 1)
                    self.reject(key, "denied", observer)
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("clipboard")
            self.assertEqual(self.metrics(), initial)
            self.assertEqual(self.ui.call("clipboard")["text"], "")
            self.key("cut", driver)
            self.assertEqual(driver.call("clipboard")["text"], "📦")
            self.metrics(content="ab", changes=1)
            self.key("paste", driver)
            self.metrics(content="a📦b", changes=2)
        finally:
            driver.disconnect()
            observer.disconnect()


if __name__ == "__main__":
    unittest.main(verbosity=2)
