"""A window-level keyboard remains usable without exposing a modal's siblings."""
import json
import string
import unittest

from lifecycle import EngineCase, center, node, until


PANEL = "appsim.keyboard"
PREFIX = PANEL + "."


class ModalKeyboard(EngineCase):
    def tap(self, target):
        self.assertTrue(self.app.tap(target)["dispatched"])

    def start(self):
        args = dict(self.inspect("modal-keyboard"), profile="iphone-17-pro", language="en-US",
                    offline=True, history=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.app = self.track(target).ready()
        root = self.app.call("tree")
        self.assertEqual(node(root, "under-count")["label"], "0")
        self.under = center(node(root, "under"))
        self.tap("present")
        self.observe("idle")
        self.tap("plain")
        until(lambda: self.app.call("look")["keyboardUp"])

    def projection(self, tree, focus):
        self.assertFalse(tree["partial"])
        ids = [n.get("id", "") for n in tree["nodes"]]
        self.assertTrue({"present", "under", "under-count"}.isdisjoint(ids))
        self.assertFalse(any(n.get("label") in ("Decoy action", "Background action", "Compose")
                             for n in tree["nodes"]))
        for key in ("heading", "plain", "secure", "custom", "close", "focus"):
            self.assertEqual(ids.count(key), 1, key)
        self.assertEqual(node(tree, "focus")["label"], focus)
        secure = node(tree, "secure")
        self.assertTrue(secure.get("secure"))
        self.assertFalse("value" in secure, "secure text escaped in the tree")
        if focus in ("plain", "secure"):
            for token in (*string.ascii_lowercase, "dismiss"):
                key = PREFIX + token
                self.assertEqual(ids.count(key), 1, key)
                item = node(tree, key)
                self.assertEqual(item["role"], "button")
                self.assertFalse(item.get("covered") or item.get("offscreen"), key)
                self.assertGreaterEqual(item["frame"][1], 538)
        else:
            self.assertFalse(any(key == PANEL or key.startswith(PREFIX) for key in ids))

    def observe(self, focus):
        self.assertTrue(self.app.call("settle", {"quiet_ms": 300})["stable"])
        keyboard = focus in ("plain", "secure")
        look = self.app.call("look")
        self.assertIs(look["keyboardUp"], keyboard)
        self.assertEqual(look["keyboardFrame"], "{{0, 538}, {402, 336}}" if keyboard else "{{0, 0}, {0, 0}}")
        plain = self.app.call("tree")
        expanded = self.app.call("tree", {"containers": True})
        self.projection(plain, focus)
        self.projection(expanded, focus)
        self.assertEqual(node(expanded, "panel")["role"], "container")
        self.assertEqual([n for n in expanded["nodes"] if n["role"] != "container"], plain["nodes"])
        return plain

    def key(self, tree, token, containers=False):
        # Hit testing and delivery use the very same point. No type command
        # or fallback coordinates can compensate for an inaccessible key.
        identifier = PREFIX + token
        x, y = center(node(tree, identifier))
        point = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        observed = self.app.call("hit_test", dict(point, containers=containers))
        self.projection(observed, node(tree, "focus")["label"])
        self.assertEqual(observed["hit"]["kind"], "exact")
        self.assertEqual(observed["nodes"][observed["hit"]["index"]], node(tree, identifier))
        self.assertTrue(self.app.call("touch", point, self.client.reserve())["dispatched"])

    def dismiss_and_close(self, tree):
        self.key(tree, "dismiss", containers=True)
        until(lambda: not self.app.call("look")["keyboardUp"])
        panel = self.observe("idle")
        # Probe the empty part of the overlay directly above the background
        # button. The same coordinate becomes actionable only after close.
        point = dict(x=self.under[0], y=self.under[1], revision=panel["geometry"]["revision"])
        blocked = self.app.call("hit_test", point)
        self.projection(blocked, "idle")
        self.assertEqual(blocked["hit"], {"kind": "none"})
        self.assertTrue(self.app.call("touch", point, self.client.reserve())["dispatched"])
        self.projection(self.app.call("tree"), "idle")
        self.tap("close")
        restored = self.app.call("hit_test", point)
        self.assertEqual(node(restored, "under-count")["label"], "0")
        self.assertEqual(restored["nodes"][restored["hit"]["index"]]["id"], "under")
        self.assertTrue(self.app.call("touch", point, self.client.reserve())["dispatched"])
        self.assertEqual(node(self.app.call("tree"), "under-count")["label"], "1")

    def test_letter_keys_and_dismiss_leave_the_modal_in_place(self):
        self.start()
        plain = self.observe("plain")
        self.key(plain, "q")
        typed = self.observe("plain")
        self.assertEqual(node(typed, "plain-value")["label"], "q")
        self.dismiss_and_close(typed)

    def test_secure_handoff_keeps_one_keyboard_and_redacts_input(self):
        self.start()
        self.tap("secure")
        tree = self.observe("secure")
        marker = "zpkc"
        for index, letter in enumerate(marker, 1):
            self.key(tree, letter)
            tree = self.app.call("tree")
            self.assertEqual(node(tree, "secure-length")["label"], str(index))
        secure = self.observe("secure")
        self.assertEqual(node(secure, "plain-value")["label"], "empty")
        observations = [secure, self.app.call("tree", {"containers": True}), self.app.manage("history")]
        self.assertFalse(marker in json.dumps(observations), "secure input echoed")
        self.dismiss_and_close(secure)

    def test_quick_reentry_starts_a_fresh_tap_sequence_on_each_field(self):
        self.start()
        # Reserve before the sequence so management traffic cannot mask a
        # pending multi-tap recognizer. Exercise both rapid taps and a brief
        # hold on the intervening field, inside the multi-tap interval.
        sequence = ("custom", "plain", "secure", "plain", "custom", "secure")
        tickets = [self.client.reserve() for _ in sequence]
        for target, ticket in zip(sequence, tickets):
            self.assertTrue(self.app.tap(target, ticket)["dispatched"])
            tree = self.app.call("tree")
            self.assertEqual(node(tree, "focus")["label"], target)
            if target in ("secure", "custom"):
                self.assertTrue(self.app.call("settle", {"quiet_ms": 150})["stable"])
        self.observe("secure")

    def test_custom_input_replaces_the_standard_keyboard_then_hands_back(self):
        self.start()
        # Switch directly, without dismissing the original panel first.
        self.tap("custom")
        self.observe("custom")
        self.tap("plain")
        returned = self.observe("plain")
        self.key(returned, "m", containers=True)
        typed = self.observe("plain")
        self.assertEqual(node(typed, "plain-value")["label"], "m")
        self.dismiss_and_close(typed)


if __name__ == "__main__":
    unittest.main(verbosity=2)
