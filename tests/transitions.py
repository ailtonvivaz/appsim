"""Drag real sheets and a navigation stack through one continuous contact."""
import json
import secrets
import time
import unittest

from lifecycle import EngineCase, center, node
from visual_pairs import decode


def stripe(shot, axis):
    """Locate the painted strip along a central scan line, in logical points."""
    width, height = (shot["geometry"][key] for key in ("width", "height"))
    _, rows = decode(shot["data"], width, height, "srgb")
    if axis == 0:
        line = next(row for i, row in enumerate(rows) if i == height // 2)
        samples = (line[i:i+3] for i in range(0, len(line), 4))
    else:
        i = (width // 2) * 4
        samples = (row[i:i+3] for row in rows)
    points = [p for p, (r, g, b) in enumerate(samples) if r > 165 and r - g > 85 and g - b > 16]
    return (points[0] + points[-1] + 1) / 2 if len(points) >= 6 else None


class Transitions(EngineCase):
    def start(self):
        args = dict(self.inspect("transitions"), profile="iphone-17-pro", language="en-US", offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.app = self.track(target).ready()
        self.menu(0)

    def settled(self):
        self.assertTrue(self.app.call("settle", {"quiet_ms": 420})["stable"])
        tree = self.app.call("tree", {"containers": True})
        self.assertFalse(tree["partial"])
        self.assertFalse(tree.get("transitioning", False))
        return tree

    def tap(self, identifier):
        self.assertTrue(self.app.tap(identifier)["dispatched"])

    def menu(self, count):
        tree = self.settled()
        self.assertEqual(node(tree, "count")["label"], str(count))
        ids = {n.get("id") for n in tree["nodes"]}
        self.assertTrue({"medium", "large", "push", "custom"}.issubset(ids))
        self.assertTrue({"marker", "pending", "confirm", "sheet", "detail"}.isdisjoint(ids))

    def page(self, mode, count=0):
        tree = self.settled()
        marker = node(tree, "marker")
        report = json.loads(marker["value"])
        if mode == "push":
            self.assertEqual(node(tree, "detail")["label"], "Track listing")
        else:
            self.assertEqual(node(tree, "title")["label"], mode.capitalize())
            self.assertEqual(node(tree, "pending")["label"], str(count))
            self.assertFalse(node(tree, "confirm").get("covered"))
            _, y, w, h = report["page"]
            height = tree["geometry"]["height"]
            self.assertGreater(w, tree["geometry"]["width"] * .8)
            self.assertGreater(y + h, height - 48)
            lower, upper = {"medium": (.35, .56), "custom": (.56, .68), "large": (0, .25)}[mode]
            self.assertTrue(lower * height <= y < upper * height, report)
            self.assertTrue(y < center({"frame": report["bar"]})[1] < marker["frame"][1], report)
        shot = self.app.call("shot", {"scale": 1})
        axis = 0 if mode == "push" else 1
        location = stripe(shot, axis)
        self.assertIsNotNone(location, mode)
        self.assertAlmostEqual(location, center(marker)[axis], delta=3)
        return tree, report, location

    def drag(self, page, axis, cancel, motion=True):
        tree, report, initial = page
        start = [3, tree["geometry"]["height"] / 2] if axis == 0 else list(center({"frame": report["bar"]}))
        finish = start[axis] + 80 if cancel else (380 if axis == 0 else 830)
        contact = dict(pointer_id=secrets.token_hex(16), revision=tree["geometry"]["revision"])
        # Reserve in advance so no management process starts between frames.
        tickets = iter([self.client.reserve() for _ in range(9)])

        def frame(phase, step, **options):
            position = start.copy()
            position[axis] += (finish - start[axis]) * step / 7
            args = dict(contact, x=position[0], y=position[1], phase=phase, **options)
            self.assertTrue(self.app.call("pointer", args, next(tickets))["dispatched"])

        frame("begin", 0, tap_count=1)
        last = time.monotonic()
        for step in range(1, 8):
            time.sleep(max(0, last + .048 - time.monotonic()))
            last = time.monotonic()
            frame("move", step)
            if step == 5:
                # Capture while the contact is live. Decode only after release.
                during = self.app.call("shot", {"scale": 1})
                active = self.app.call("tree")
        frame("cancel" if cancel else "end", 7)
        self.assertEqual(during["geometry"]["revision"], contact["revision"])
        moved = stripe(during, axis)
        self.assertIsNotNone(moved, "missing strip during drag")
        self.assertIs(active.get("transitioning"), True)
        if motion:
            self.assertGreater(moved - initial, 8 if cancel else 70)
        else:
            self.assertAlmostEqual(moved, initial, delta=1)

    def restored(self, before, after):
        self.assertEqual(after[1], before[1])
        self.assertEqual(node(after[0], "marker")["frame"], node(before[0], "marker")["frame"])
        self.assertAlmostEqual(after[2], before[2], delta=1)

    def sheet(self, mode):
        self.start()
        self.tap(mode)
        self.page(mode, 0)
        self.tap("confirm")
        self.menu(1)
        self.tap(mode)
        before = self.page(mode, 1)
        self.drag(before, 1, cancel=True)
        returned = self.page(mode, 1)
        self.restored(before, returned)
        self.drag(returned, 1, cancel=False)
        self.menu(1)
        self.assertIsNone(stripe(self.app.call("shot", {"scale": 1}), 1))
        self.tap(mode)
        self.restored(before, self.page(mode, 1))

    def test_medium_sheet(self):
        self.sheet("medium")

    def test_detent_selected_during_appearance(self):
        self.sheet("custom")

    def test_large_sheet(self):
        self.sheet("large")

    def test_reduced_motion_keeps_the_system_fade(self):
        self.start()
        self.app.call("display_setting", {"name": "reduce_motion", "value": "on"}, self.client.reserve())
        self.assertTrue(self.app.call("look")["reduceMotion"])
        self.tap("medium")
        before = self.page("medium")
        self.drag(before, 1, cancel=True, motion=False)
        self.restored(before, self.page("medium"))
        self.tap("confirm")
        self.menu(1)

    def test_interactive_pop(self):
        self.start()
        self.tap("push")
        before = self.page("push")
        self.drag(before, 0, cancel=True)
        returned = self.page("push")
        self.restored(before, returned)
        self.drag(returned, 0, cancel=False)
        self.menu(0)
        self.assertIsNone(stripe(self.app.call("shot", {"scale": 1}), 0))
        self.tap("push")
        self.restored(before, self.page("push"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
