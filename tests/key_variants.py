"""Drive letter variants through normal phone contacts, including cancellation."""
import time
import unittest

from lifecycle import node, until
from counter import pixel
from pointer import Contacts, contact, label


KEY = "appsim.keyboard."


class KeyVariants(Contacts):
    def launch_field(self, name, language="pt-BR", profile="iphone-17-pro"):
        args = dict(self.inspect("input"), language=language, profile=profile, offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertTrue(run.tap(name)["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        return run

    def choose(self, run, key, delta, expected, cancel=False, theme=None):
        identifier = KEY + key
        point = contact(run, identifier)
        before = label(run, "mirror")
        def read():
            return node(run.call("tree"), identifier)

        item = read()
        self.assertIsNone(item.get("value"))
        self.send(run, point, "begin")
        until(lambda: read().get("value") == item["label"], timeout=2)
        x = point["x"] + delta
        self.send(run, point, "move", x=x)
        until(lambda: read().get("value") == expected, timeout=2)
        self.assertEqual(label(run, "mirror"), before)
        if theme:
            # Compare the former highlight to a neutral neighbor. A transparent
            # label backed by an opaque layer can leave a black rectangle.
            shot = run.call("shot", {"scale": 1})["data"]
        self.send(run, point, "cancel" if cancel else "end", x=x)
        self.assertIsNone(read().get("value"))
        after = before if cancel or expected is None else ("" if before == "empty" else before) + expected
        until(lambda: label(run, "mirror") == after, timeout=2)
        if theme:
            y = item["frame"][1] - 46
            shift = 40 if delta > 0 else -40
            neutral = pixel(shot, int(point["x"] + shift - 6), y)
            original = pixel(shot, int(point["x"] - 6), y)
            selected = pixel(shot, int(x - 6), y)
            self.assertTrue(all(abs(a - b) <= 3 for a, b in zip(neutral, original)), (neutral, original))
            self.assertTrue(min(original) > 225 if theme == "light" else max(original) < 110, original)
            self.assertGreater(selected[2] - selected[0], 140, selected)

    def test_drag_left_and_right_with_two_appearances(self):
        run = self.launch_field("plain")
        run.call("appearance", {"value": "light"}, self.client.reserve())
        self.assertTrue(run.tap(KEY + "shift")["dispatched"])
        self.choose(run, "a", 120, "Ã", theme="light")
        self.choose(run, "c", 40, "ç")
        run.call("appearance", {"value": "dark"}, self.client.reserve())
        self.choose(run, "o", -80, "ô", theme="dark")
        self.choose(run, "e", 40, "é")
        self.assertTrue(run.tap(KEY + "delete")["dispatched"])
        self.assertEqual(label(run, "mirror"), "Ãçô")

    def test_cancel_outside_release_disconnect_and_rotation(self):
        run = self.launch_field("plain", "en-US", "iphone-15-pro")
        self.choose(run, "e", 40, "é", cancel=True)
        self.choose(run, "n", -146, None)
        for event in ("disconnect", "rotate"):
            point = contact(run, KEY + "o")
            self.send(run, point, "begin")
            until(lambda: node(run.call("tree"), KEY + "o").get("value") == "o", timeout=2)
            if event == "disconnect":
                run.disconnect()
            else:
                run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
                until(lambda: run.call("geometry")["geometry"]["width"] == 852, timeout=3)
            until(lambda: not node(run.call("tree"), KEY + "o").get("value"), timeout=2)
            self.assertEqual(label(run, "mirror"), "empty")
        self.choose(run, "i", -44, "í")
        self.choose(run, "u", 0, "u")
        self.assertTrue(run.tap(KEY + "a")["dispatched"])
        self.assertEqual(label(run, "mirror"), "íua")

    def test_secure_variant_does_not_expose_a_value(self):
        run = self.launch_field("secret", "en-US")
        point = contact(run, KEY + "c")
        self.send(run, point, "begin")
        time.sleep(.6)
        x = point["x"] + 40
        self.send(run, point, "move", x=x)
        tree = run.call("tree")
        self.assertFalse(node(tree, KEY + "c").get("value"))
        self.assertNotIn("ç", str(tree))
        self.assertEqual(node(tree, "length")["label"], "0")
        self.send(run, point, "end", x=x)
        self.assertEqual(label(run, "length"), "1")
        self.assertNotIn("ç", str(run.call("tree")))
        self.assertTrue(run.tap(KEY + "delete")["dispatched"])
        self.assertEqual(label(run, "length"), "0")


if __name__ == "__main__":
    unittest.main(verbosity=2)
