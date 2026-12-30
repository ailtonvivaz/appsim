"""Match SwiftUI's own recipient and counters against point observations."""
import secrets
import unittest

from lifecycle import EngineCase, center, node, until


class Overlap(EngineCase):
    def start(self):
        args = dict(self.inspect("overlap"), profile="iphone-15-pro", offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.app = self.track(target).ready()
        until(lambda: any(n.get("id") == "overlap.switch" for n in self.app.call("tree")["nodes"]))
        tree = self.state("none", 0, 0)
        self.assertEqual(node(tree, "overlap.point")["label"], "none")
        return tree

    def state(self, recipient, taps, changes):
        self.assertTrue(self.app.call("settle", {"quiet_ms": 200})["stable"])
        tree = self.app.call("tree")
        self.assertFalse(tree["partial"])
        labels = tuple(node(tree, "overlap." + key)["label"] for key in ("recipient", "taps", "changes"))
        self.assertEqual(labels, (recipient, str(taps), str(changes)))
        ids = [n.get("id") for n in tree["nodes"]]
        self.assertEqual(ids.count("overlap.Ink"), 1)
        self.assertEqual(ids.count("overlap.Clay"), 1 - changes % 2)
        return tree

    def intersection(self, tree):
        x, y, w, h = node(tree, "overlap.Ink")["frame"]
        a, b, c, d = node(tree, "overlap.Clay")["frame"]
        left, top = max(x, a), max(y, b)
        right, bottom = min(x + w, a + c), min(y + h, b + d)
        self.assertGreater(right, left)
        self.assertGreater(bottom, top)
        return (left + right) / 2, (top + bottom) / 2

    def press(self, mode, tree, point, expected=None):
        args = dict(x=point[0], y=point[1], revision=tree["geometry"]["revision"])
        # Keep measuring the physical gesture if the observer misclassifies
        # the point. Neither path may fall back to a different coordinate.
        with self.subTest(mode=mode, point=point, expected=expected):
            observation = self.app.call("hit_test", args)
            self.assertEqual(observation["revision"], tree["revision"])
            hit = observation["hit"]
            if expected is None:
                self.assertEqual(hit, {"kind": "none"})
            elif expected == "Clay" and hit["kind"] == "ambiguous":
                self.assertEqual(hit, {"kind": "ambiguous"})
            else:
                self.assertIn(hit["kind"], ("grouped", "exact"))
                self.assertEqual(observation["nodes"][hit["index"]].get("id"), "overlap." + expected)

        if mode == "touch":
            reply = self.app.call("touch", args, self.client.reserve())
            self.assertTrue(reply["dispatched"])
        else:
            contact = dict(args, pointer_id=secrets.token_hex(16))
            begin, end = self.client.reserve(), self.client.reserve()
            first = self.app.call("pointer", dict(contact, phase="begin", tap_count=1), begin)
            last = self.app.call("pointer", dict(contact, phase="end"), end)
            self.assertTrue(first["dispatched"] and last["dispatched"])

    def toggle(self, mode, tree):
        button = node(tree, "overlap.switch")
        self.assertEqual(button["role"], "button")
        self.press(mode, tree, center(button), "switch")

    def exercise_layers(self, mode):
        initial = self.start()
        point = self.intersection(initial)
        self.press(mode, initial, point, "Clay")
        front = self.state("Clay", 1, 0)
        measured = node(front, "overlap.point")["label"]
        self.assertRegex(measured, r"^\d+,\d+$")

        self.toggle(mode, front)
        exposed = self.state("Clay", 1, 1)
        self.assertEqual(node(exposed, "overlap.Ink")["frame"], node(initial, "overlap.Ink")["frame"])
        self.press(mode, exposed, point, "Ink")
        back = self.state("Ink", 2, 1)
        self.assertEqual(node(back, "overlap.point")["label"], measured)

        self.toggle(mode, back)
        restored = self.state("Ink", 2, 2)
        self.assertEqual(self.intersection(restored), point)
        self.press(mode, restored, point, "Clay")
        again = self.state("Clay", 3, 2)
        self.assertEqual(node(again, "overlap.point")["label"], measured)

    def exercise_margins(self, mode):
        tree = self.start()
        _, y = self.intersection(tree)
        width = tree["geometry"]["width"]
        left = node(tree, "overlap.Ink")["frame"][0]
        x, _, w, _ = node(tree, "overlap.Clay")["frame"]
        for side in (left / 2, (x + w + width) / 2):
            self.press(mode, tree, (side, y))
            unchanged = self.state("none", 0, 0)
            self.assertEqual(unchanged["revision"], tree["revision"])

    def test_touch_layers(self):
        self.exercise_layers("touch")

    def test_pointer_layers(self):
        self.exercise_layers("pointer")

    def test_switch_follows_content_across_scroll_offsets(self):
        tree = self.start()
        x, y = center(node(tree, "overlap.switch"))
        for changes, (start, end) in enumerate(((670, 410), (410, 670)), 1):
            drag = dict(x=x, y=start, to_x=x, to_y=end, ms=520,
                        revision=tree["geometry"]["revision"])
            self.assertTrue(self.app.call("swipe", drag, self.client.reserve())["dispatched"])
            tree = self.state("none", 0, changes - 1)
            _, moved = center(node(tree, "overlap.switch"))
            if changes == 1:
                self.assertLess(moved, y - 40)
            else:
                self.assertAlmostEqual(moved, y, delta=1)
            self.toggle("pointer" if changes == 1 else "touch", tree)
            tree = self.state("none", 0, changes)

    def test_touch_margins(self):
        self.exercise_margins("touch")

    def test_pointer_margins(self):
        self.exercise_margins("pointer")


if __name__ == "__main__":
    unittest.main(verbosity=2)
