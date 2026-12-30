"""Cross-check whole accessibility frames against visible UIKit pixels and taps."""
import unittest

from lifecycle import EngineCase, EngineError, center, node, until
from visual_pairs import decode


PAGE = (245, 248, 252)
PEER = (110, 62, 159)
DIAL = (21, 107, 193)
ABOVE = (2, 125, 102)
BELOW = (170, 63, 74)


class ClippedTargets(EngineCase):
    def start(self):
        args = dict(self.inspect("clipped-targets"), profile="iphone-15-pro", offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.ui = self.track(target).ready()
        self.assertIs(self.ui.call("settle", {"quiet_ms": 150})["stable"], True)
        tree = self.ui.call("tree")
        self.geometry = tree["geometry"]
        self.assertEqual((self.geometry["width"], self.geometry["height"]), (393, 852))
        self.assertFalse(tree["partial"])
        return tree

    def scroll(self, tree, position):
        self.assertIs(self.ui.tap(position)["dispatched"], True)
        self.assertIs(self.ui.call("settle", {"quiet_ms": 150})["stable"], True)
        changed = self.ui.call("tree", {"since": tree["revision"]})
        self.assertNotIn("unchanged", changed)
        self.assertNotEqual(changed["revision"], tree["revision"])
        self.assertEqual(changed["geometry"], self.geometry)
        self.assertFalse(changed["partial"] or changed.get("scrolling"))
        same = self.ui.call("tree", {"since": changed["revision"]})
        self.assertIs(same["unchanged"], True)
        return changed

    def check_node(self, tree, name, frame, status="visible"):
        item = node(tree, name)
        self.assertEqual(item["frame"], frame, name)
        self.assertIs(item.get("offscreen", False), status == "offscreen", name)
        self.assertIs(item.get("covered", False), status == "covered", name)
        if name == "dial":
            self.assertEqual(item["role"], "slider")
            self.assertEqual(item["value"], "1")
            if status == "visible":
                self.assertRegex(item["adjustment"], r"^[0-9a-f]{64}\Z")
            else:
                self.assertNotIn("adjustment", item)
        return item

    def hit(self, tree, point, name=None):
        args = dict(x=point[0], y=point[1], revision=self.geometry["revision"])
        observed = self.ui.call("hit_test", args)
        self.assertEqual(observed["revision"], tree["revision"])
        self.assertEqual(observed["nodes"], tree["nodes"])
        hit = observed["hit"]
        if name is None:
            self.assertEqual(hit, {"kind": "none"})
        else:
            self.assertEqual(hit["kind"], "grouped" if name == "proxy" else "exact")
            self.assertEqual(observed["nodes"][hit["index"]]["id"], name)
        return args

    def touch(self, tree, point, name, total):
        args = self.hit(tree, point, name)
        self.assertIs(self.ui.call("touch", args, self.client.reserve())["dispatched"], True)
        until(lambda: node(self.ui.call("tree"), "taps")["label"] == str(total), timeout=3)
        after = self.ui.call("tree")
        self.assertEqual(node(after, "last")["label"], name)
        self.assertEqual(node(after, "taps")["label"], str(total))
        return after

    def pixels(self, samples):
        shot = self.ui.call("shot", {"scale": 1})
        self.assertEqual(shot["geometry"]["revision"], self.geometry["revision"])
        _, rows = decode(shot["data"], 393, 852, "srgb")
        bitmap = list(rows)
        for (x, y), expected in samples.items():
            actual = tuple(bitmap[y][4*x:4*x+3])
            self.assertLessEqual(max(abs(a - b) for a, b in zip(actual, expected)), 12,
                                 (x, y, actual, expected))

    def test_scrolled_out_rows_stay_in_tree_and_become_reachable_again(self):
        tree = self.start()
        peer = self.check_node(tree, "peer", [36, 164, 321, 84])
        first = self.check_node(tree, "above", [36, 170, 321, 48], "offscreen")
        last = self.check_node(tree, "below", [36, 470, 321, 48], "offscreen")
        dial = self.check_node(tree, "dial", [36, 314, 321, 72])
        self.hit(tree, center(first), "peer")
        self.hit(tree, center(last))
        self.hit(tree, center(dial), "dial")
        self.pixels({(48, 194): PEER, (48, 350): DIAL, (48, 494): PAGE})
        tree = self.touch(tree, center(peer), "peer", 1)

        hidden = self.scroll(tree, "hidden")
        self.check_node(hidden, "above", [36, 32, 321, 48], "offscreen")
        clipped = self.check_node(hidden, "dial", [36, 176, 321, 72], "offscreen")
        last = self.check_node(hidden, "below", [36, 332, 321, 48])
        self.hit(hidden, center(clipped), "peer")
        self.pixels({(48, 212): PEER, (48, 356): BELOW})
        hidden = self.touch(hidden, center(last), "below", 2)
        restored = self.scroll(hidden, "middle")
        visible = self.check_node(restored, "dial", dial["frame"])
        self.check_node(restored, "below", [36, 470, 321, 48], "offscreen")
        restored = self.touch(restored, center(visible), "dial", 3)
        x, y = center(visible)
        args = dict(x=x, y=y, revision=self.geometry["revision"], direction="increment",
                    target=node(restored, "dial")["adjustment"])
        self.assertIs(self.ui.call("adjust", args, self.client.reserve())["dispatched"], True)
        final = self.ui.call("tree")
        self.assertEqual(node(final, "dial")["value"], "2")
        self.assertEqual(node(final, "taps")["label"], "3")

    def test_only_the_visible_strip_can_receive_a_tap_when_center_is_clipped(self):
        tree = self.start()
        token = node(tree, "dial")["adjustment"]
        for taps, (position, y, strip, center_hit, color) in enumerate((
                ("upper", 206, 269, "peer", PEER), ("lower", 420, 430, None, PAGE)), 1):
            tree = self.scroll(tree, position)
            item = self.check_node(tree, "dial", [36, y, 321, 72], "covered")
            point = (center(item)[0], strip)
            self.hit(tree, center(item), center_hit)
            self.pixels({(48, y + 36): color, (48, strip): DIAL})
            # Even a valid physical hit on the strip must not revive an old adjustment.
            args = self.hit(tree, point, "dial")
            with self.assertRaisesRegex(EngineError, "^stale_target$"):
                self.ui.call("adjust", dict(args, direction="increment", target=token),
                             self.client.reserve())
            tree = self.touch(tree, point, "dial", taps)
            self.assertEqual(node(tree, "dial")["value"], "1")
        first = self.check_node(tree, "above", [36, 276, 321, 48])
        self.pixels({(48, 300): ABOVE})
        self.touch(tree, center(first), "above", 3)

    def test_nested_and_virtual_leaves_obey_their_own_clipping_ancestors(self):
        tree = self.start()
        nested = self.check_node(tree, "nested", [24, 592, 165, 72], "covered")
        proxy = self.check_node(tree, "proxy", [204, 592, 165, 72], "covered")
        buried = self.check_node(tree, "buried", [204, 674, 165, 38], "offscreen")
        for item in (nested, proxy, buried):
            self.hit(tree, center(item))
        self.pixels({(46, 601): (151, 83, 9), (225, 601): (9, 119, 143),
                     (46, 628): PAGE, (225, 628): PAGE, (225, 692): PAGE})
        tree = self.touch(tree, (106, 601), "nested", 1)
        self.touch(tree, (286, 601), "proxy", 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
