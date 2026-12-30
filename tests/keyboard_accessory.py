"""Measure app-supplied accessory views separately from the keyboard keys."""
import json
import unittest

from lifecycle import EngineCase, center, node, until
from counter import pixel


KEY = "appsim.keyboard."
BARS = {"amount": (44, (24, 96, 210)), "notes": (48, (7, 128, 108))}


class KeyboardAccessory(EngineCase):
    def start(self, profile):
        args = dict(self.inspect("keyboard-accessory"), profile=profile, language="en-US", offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.app = self.track(target).ready()
        self.portrait = [402, 874] if profile == "iphone-17-pro" else [393, 852]
        self.wide = False

    def tap(self, identifier):
        tree = self.app.call("tree")
        item = node(tree, identifier)
        self.assertFalse(item.get("covered") or item.get("offscreen"), identifier)
        x, y = center(item)
        point = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        if identifier in ("next", "close"):
            hit = self.app.call("hit_test", point)
            self.assertIn(hit["hit"]["kind"], ("exact", "grouped"))
            self.assertEqual(hit["nodes"][hit["hit"]["index"]]["id"], identifier)
        self.assertTrue(self.app.call("touch", point, self.client.reserve())["dispatched"])

    def rotate(self, wide):
        args = {"orientation": "landscape" if wide else "portrait"}
        self.assertTrue(self.app.call("rotate", args, self.client.reserve())["dispatched"])
        self.wide = wide
        until(lambda: self.app.call("look")["size"] == (self.portrait[::-1] if wide else self.portrait))

    def observe(self, focus, values, actions, visibility):
        self.assertTrue(self.app.call("settle", {"quiet_ms": 320})["stable"])
        tree = self.app.call("tree", {"containers": True})
        self.assertFalse(tree["partial"])
        look = self.app.call("look")
        marker = node(tree, "report")
        report = json.loads(marker["value"])
        self.assertEqual(report["focus"], focus)
        self.assertEqual(report["values"], values)
        self.assertEqual(report["actions"], actions)
        self.assertEqual(report["visibility"], visibility)

        width, height = self.portrait[::-1] if self.wide else self.portrait
        self.assertEqual(look["size"], [width, height])
        base = 209 if self.wide else 336
        extra, color = BARS.get(focus, (0, None))
        shown = focus != "none"
        occupied = base + extra if shown else (21 if self.wide else 34)
        top = height - occupied
        guide = [0, top, width, occupied]
        self.assertEqual(report["guide"], guide)
        self.assertEqual(marker["frame"][1] + marker["frame"][3], top)
        self.assertIs(look["keyboardUp"], shown)
        frame = "{{0, %d}, {%d, %d}}" % (top, width, occupied) if shown else "{{0, 0}, {0, 0}}"
        self.assertEqual(look["keyboardFrame"], frame)
        if shown:
            self.assertEqual(report["will"], guide)
            self.assertEqual(report["did"], guide)

        safe_top, left, _, right = look["safeArea"]
        for key in ("amount", "phone", "notes"):
            field = node(tree, key)
            self.assertFalse(field.get("covered") or field.get("offscreen"), key)
            x, y, w, h = field["frame"]
            self.assertTrue(left <= x < x + w <= width - right, field)
            self.assertTrue(safe_top <= y < y + h <= top, field)

        ids = [n.get("id", "") for n in tree["nodes"]]
        for name in BARS:
            self.assertEqual(ids.count(name + "-bar"), int(name == focus))
            expected = [0, top, width, extra] if name == focus else []
            self.assertEqual(report[name], expected)
            if expected:
                self.assertEqual(node(tree, name + "-bar")["frame"], expected)
        for key in ("next", "close"):
            self.assertEqual(ids.count(key), int(bool(extra)))
            if extra:
                x, y, w, h = node(tree, key)["frame"]
                self.assertTrue(left <= x < x + w <= width - right)
                self.assertEqual((y, h), (top, extra))
        keys = [n for n in tree["nodes"] if n.get("id", "").startswith(KEY)]
        if shown:
            # Adding the accessory must not stretch or move the key rows.
            first = "q" if focus == "notes" else "1"
            self.assertEqual(ids.count(KEY + first), 1)
            self.assertEqual(ids.count(KEY + "dismiss"), 1)
            if focus != "notes":
                self.assertNotIn(KEY + "return", ids)
            self.assertTrue(height - base <= node(tree, KEY + first)["frame"][1] < height - base + 32)
            for key in keys:
                _, y, _, h = key["frame"]
                self.assertTrue(height - base <= y < y + h <= height, key)
        else:
            self.assertEqual(keys, [])

        # The midpoint between the buttons contains only the bar background.
        # After a handoff or dismissal neither old bar may remain painted.
        shot = self.app.call("shot", {"scale": 1})
        self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
        sample = pixel(shot["data"], width // 2, height - base - 22)
        for _, tint in BARS.values():
            distance = max(abs(a - b) for a, b in zip(sample, tint))
            self.assertEqual(distance <= 8, tint == color, (focus, sample, tint))

    def test_direct_handoffs_change_height_and_route_keys_without_hiding(self):
        self.start("iphone-17-pro")
        self.observe("none", ["", "", ""], [0, 0], [0, 0])
        self.tap("amount")
        self.observe("amount", ["", "", ""], [0, 0], [1, 0])
        self.tap(KEY + "4")
        self.tap("next")
        self.observe("phone", ["4", "", ""], [1, 0], [1, 0])
        self.tap(KEY + "7")
        self.tap("notes")
        self.observe("notes", ["4", "7", ""], [1, 0], [1, 0])
        self.tap(KEY + "q")
        self.tap("next")
        self.observe("amount", ["4", "7", "q"], [2, 0], [1, 0])
        self.tap("close")
        self.observe("none", ["4", "7", "q"], [2, 1], [1, 1])

    def test_refresh_while_focused_preserves_selection_and_keys(self):
        self.start("iphone-17-pro")
        self.tap("amount")
        self.tap(KEY + "3")
        self.observe("amount", ["3", "", ""], [0, 0], [1, 0])
        first = node(self.app.call("tree"), KEY + "1")["frame"]
        for index, height in enumerate((68, 0, 68)):
            self.tap("change")
            self.assertTrue(self.app.call("settle", {"quiet_ms": 330})["stable"])
            tree = self.app.call("tree", {"containers": True})
            report = json.loads(node(tree, "report")["value"])
            guide = [0, 538 - height, 402, 336 + height]
            self.assertEqual(report["visibility"], [1, 0])
            self.assertEqual(report["focus"], "amount")
            self.assertEqual(report["amount"], [0, 538 - height, 402, height] if height else [])
            self.assertEqual(report["values"][0], "312"[:index + 1])
            self.assertEqual(report["guide"], guide)
            self.assertEqual(report["will"], guide)
            self.assertEqual(report["did"], guide)
            self.assertEqual(node(tree, KEY + "1")["frame"], first)
            self.assertEqual(sum(n.get("id") == "close" for n in tree["nodes"]), int(height > 0))
            self.tap(KEY + str(index + 1))
        self.tap("close")
        self.observe("none", ["3123", "", ""], [0, 1], [1, 1])

    def test_rotation_app_close_and_builtin_dismissal(self):
        self.start("iphone-15-pro")
        self.tap("notes")
        self.observe("notes", ["", "", ""], [0, 0], [1, 0])
        self.rotate(True)
        self.observe("notes", ["", "", ""], [0, 0], [1, 0])
        self.tap(KEY + "a")
        self.tap("close")
        self.observe("none", ["", "", "a"], [0, 1], [1, 1])
        self.tap("amount")
        self.observe("amount", ["", "", "a"], [0, 1], [2, 1])
        self.tap(KEY + "3")
        self.rotate(False)
        self.observe("amount", ["3", "", "a"], [0, 1], [2, 1])
        self.tap(KEY + "dismiss")
        self.observe("none", ["3", "", "a"], [0, 1], [2, 2])


if __name__ == "__main__":
    unittest.main(verbosity=2)
