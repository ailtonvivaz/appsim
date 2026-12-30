"""Compare the dial legend with its real key target and committed value."""
import json
import unittest

from lifecycle import node, until
from pointer import Contacts, contact
from visual_pairs import decode


KEY = "appsim.keyboard."


def bands(pixels, rect, dark):
    """Get each distinct horizontal band of ink, ignoring the key edges."""
    x, y, w, h = rect
    spans = []
    for j in range(2, h - 2):
        row = pixels[y + j]
        columns = []
        for i in range(10, w - 10):
            start = 4 * (x + i)
            light = sum(row[start:start + 3]) > 3 * 165
            if dark == light:
                columns.append(i)
        if not columns:
            continue
        if spans and j == spans[-1][1] + 1:
            top, _, left, right = spans[-1]
            spans[-1] = (top, j, min(left, columns[0]), max(right, columns[-1]))
        else:
            spans.append((j, j, columns[0], columns[-1]))
    return spans


class DialPad(Contacts):
    def text(self, run):
        status = json.loads(node(run.call("tree"), "report")["value"])
        return status["values"][1]

    def inspect_digits(self, run, dark):
        run.call("appearance", {"value": "dark" if dark else "light"}, self.client.reserve())
        self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
        tree = run.call("tree")
        keys = [n for n in tree["nodes"] if n.get("id", "").startswith(KEY)]
        expected = [KEY + name for name in list("0123456789+") + ["delete", "dismiss"]]
        self.assertCountEqual([n["id"] for n in keys], expected)
        shot = run.call("shot", {"scale": 1})
        width, height = [shot["geometry"][k] for k in ("width", "height")]
        _, rows = decode(shot["data"], width, height, "srgb")
        pixels = list(rows)
        for digit in "0123456789":
            key = node(tree, KEY + digit)
            self.assertEqual(key["label"], digit)
            self.assertFalse(key.get("covered") or key.get("offscreen"))
            ink = bands(pixels, key["frame"], dark)
            if digit in "01":
                self.assertEqual(len(ink), 1, (digit, ink))
                continue
            self.assertEqual(len(ink), 2, (digit, ink))
            top, bottom, left, right = ink[1]
            self.assertGreaterEqual(bottom - top, 3)
            self.assertGreater(top - ink[0][1], 2)
            self.assertGreater(right - left, 12)
            self.assertAlmostEqual(left + right, key["frame"][2], delta=6)

    def test_legends_remain_part_of_one_digit_in_both_orientations(self):
        run = self.start("keyboard-accessory")
        self.assertTrue(run.tap("phone")["dispatched"])
        self.inspect_digits(run, False)
        self.assertTrue(run.tap(KEY + "7")["dispatched"])
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("geometry")["geometry"]["width"] == 874, timeout=4)
        self.inspect_digits(run, True)
        self.assertTrue(run.tap(KEY + "2")["dispatched"])
        self.assertEqual(self.text(run), "72")

    def test_direct_plus_and_held_symbols_are_limited_to_phone_fields(self):
        run = self.start("keyboard-accessory")
        self.assertTrue(run.tap("phone")["dispatched"])
        self.assertTrue(run.tap(KEY + "+")["dispatched"])
        expected = "+"
        for symbol, delta, finish in (("*", 44, "end"), ("#", 88, "cancel"), ("#", 88, "end")):
            point = contact(run, KEY + "+")
            self.send(run, point, "begin")
            until(lambda: node(run.call("tree"), KEY + "+").get("value") == "+", timeout=2)
            x = point["x"] + delta
            self.send(run, point, "move", x=x)
            self.assertEqual(node(run.call("tree"), KEY + "+").get("value"), symbol)
            self.assertEqual(self.text(run), expected)
            self.send(run, point, finish, x=x)
            if finish == "end":
                expected += symbol
            self.assertEqual(self.text(run), expected)
        self.assertTrue(run.tap("amount")["dispatched"])
        tree = run.call("tree")
        self.assertNotIn(KEY + "+", [n.get("id") for n in tree["nodes"]])
        self.assertEqual(node(tree, "phone")["value"], "+*#")


if __name__ == "__main__":
    unittest.main(verbosity=2)
