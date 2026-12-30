"""Exercise UIKit editing and submission through the public control channel."""
from contextlib import closing
import json
import sqlite3
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


class Editing(EngineCase):
    def setUp(self):
        super().setUp()
        args = dict(self.inspect("editing"), language="pt-BR", offline=True, history=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.ui = self.track(target).ready()
        self.revision = self.ui.call("tree")["geometry"]["revision"]

    def focus(self, field):
        self.assertTrue(self.ui.tap(field)["dispatched"])
        until(lambda: self.ui.call("look")["keyboardUp"], timeout=3)

    def tap_keys(self, *names):
        for name in names:
            self.assertTrue(self.ui.tap("appsim.keyboard." + name)["dispatched"])

    def label(self, name):
        return node(self.ui.call("tree"), name)["label"]

    def echo(self, value):
        until(lambda: self.label("echo") == value, timeout=3)

    def type_text(self, text):
        args = dict(text=text, revision=self.revision)
        self.assertTrue(self.ui.call("type", args, self.client.reserve())["dispatched"])

    def key(self, value):
        args = dict(key=value, revision=self.revision)
        ticket = self.client.reserve()
        result = self.ui.call("key", args, ticket)
        self.assertTrue(result["dispatched"])
        self.assertEqual(set(result), {"dispatched", "sequence"})
        return ticket

    def test_double_tap_in_one_editor_still_selects_a_word(self):
        self.focus("name")
        self.type_text("alice bob")
        self.echo("alice bob")
        self.assertTrue(self.ui.call("settle", {"quiet_ms": 610})["stable"])
        x, y, _, height = node(self.ui.call("tree"), "name")["frame"]
        args = dict(x=x + 25, y=y + height / 2, revision=self.revision)
        self.assertTrue(self.ui.call("double_tap", args, self.client.reserve())["dispatched"])
        self.assertTrue(self.ui.call("settle", {"quiet_ms": 310})["stable"])
        self.type_text("leo")
        self.echo("leo bob")

    def test_literal_typing_and_virtual_actions(self):
        self.focus("name")
        self.type_text("ana maria")
        self.echo("ana maria")
        self.focus("decimal")
        self.tap_keys("1", "decimal", "5")
        self.echo("1,5")
        self.focus("notes")
        self.type_text("one")
        self.tap_keys("return")
        self.type_text("two")
        self.echo("one↵two")
        self.assertEqual(self.label("callbacks"), "returns 0 submits 0")
        self.focus("veto")
        self.tap_keys("return")
        self.assertEqual(self.label("callbacks"), "returns 1 submits 0")
        self.assertTrue(self.ui.call("look")["keyboardUp"])
        self.focus("prefilled")
        self.tap_keys("return")
        until(lambda: not self.ui.call("look")["keyboardUp"], timeout=3)
        self.assertEqual(self.label("callbacks"), "returns 2 submits 1")

    def test_touch_keyboard_capitalizes_words_and_respects_manual_shift(self):
        self.focus("name")
        self.tap_keys("a", "n", "a", "space", "m", "a", "r", "i", "a")
        self.echo("Ana Maria")
        self.tap_keys("space", "shift", "d", "e")
        self.echo("Ana Maria de")
        self.tap_keys("space", "f", "shift", "a")
        self.echo("Ana Maria de FA")
        self.key("select_all")
        self.tap_keys("a", "n", "a")
        self.echo("Ana")
        self.type_text(" maria")
        self.echo("Ana maria")

    def test_replace_prefilled_text_and_apply_the_apps_change_mask(self):
        self.focus("prefilled")
        self.key("select_all")
        self.assertEqual(self.label("echo"), "unchanged")
        self.type_text("Renée👩🏽‍💻")
        self.echo("Renée👩🏽‍💻")
        self.key("delete_backward")
        self.echo("Renée")
        self.key("select_all")
        self.key("delete_backward")
        self.echo("empty")
        self.focus("mask")
        self.key("select_all")
        self.type_text("987654")
        self.echo("987-654")
        self.key("delete_backward")
        self.echo("987-65")
        self.key("select_all")
        self.type_text("1234")
        self.echo("123-4")

    def test_multiline_return_inserts_a_break_and_replaces_selection(self):
        self.focus("notes")
        self.type_text("first")
        self.key("return")
        self.type_text("last")
        self.echo("first↵last")
        self.key("select_all")
        self.key("return")
        self.echo("↵")
        self.key("delete_backward")
        self.echo("empty")
        self.assertEqual(self.label("callbacks"), "returns 0 submits 0")

    def test_return_honors_veto_and_submits_only_once_across_replay(self):
        self.focus("veto")
        self.key("return")
        self.assertEqual(self.label("callbacks"), "returns 1 submits 0")
        self.type_text("still focused")
        self.echo("still focused")
        self.focus("prefilled")
        ticket = self.key("return")
        until(lambda: not self.ui.call("look")["keyboardUp"], timeout=3)
        self.ui.disconnect()
        args = dict(key="return", revision=self.revision)
        self.assertEqual(self.ui.call("key", args, ticket)["state"], "complete")
        self.assertEqual(self.label("callbacks"), "returns 2 submits 1")
        with self.assertRaisesRegex(EngineError, "^no_focus$"):
            self.key("return")

    def test_secret_selection_replacement_and_deletion_never_echo_text(self):
        self.focus("secret")
        marker = "private-editing-canary"
        self.type_text(marker)
        self.echo(f"private {len(marker)}")
        ticket = self.key("select_all")
        tree = self.ui.call("tree")
        self.assertTrue(node(tree, "secret")["secure"])
        self.assertNotIn("value", node(tree, "secret"))
        self.type_text("xy")
        self.echo("private 2")
        self.key("select_all")
        self.key("delete_backward")
        self.echo("private 0")
        observations = [tree, self.ui.manage("history"), self.ui.manage("status"),
                        self.client.manage("operation", ticket=ticket)]
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            self.assertFalse(any(marker in row for row in db.iterdump()), "private input persisted")
        self.assertFalse(marker in json.dumps(observations), "private input echoed")

    def test_key_requires_focus_current_geometry_valid_arguments_and_control(self):
        self.assertIn("key", self.ui.call("hello")["commands"])
        for key in ("select_all", "delete_backward", "return"):
            with self.subTest(key=key), self.assertRaisesRegex(EngineError, "^no_focus$"):
                self.key(key)
        self.focus("prefilled")
        valid = dict(key="return", revision=self.revision)
        for args in (dict(key="return"), dict(valid, key="not_a_key"), dict(valid, text="extra")):
            with self.subTest(args=args), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.ui.call("key", args, self.client.reserve())
        with self.assertRaisesRegex(EngineError, "^stale_geometry$"):
            self.ui.call("key", dict(valid, revision=self.revision+1), self.client.reserve())
        grant = self.ui.manage("grant", args={"role": "observer"})
        observer = Run(Client(CLI, grant["auth"]), self.ui.target, self.root)
        try:
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("key", valid, observer.client.reserve())
        finally:
            observer.disconnect()
        self.assertEqual(self.label("callbacks"), "returns 0 submits 0")
        self.assertEqual(self.label("echo"), "unchanged")


if __name__ == "__main__":
    unittest.main(verbosity=2)
