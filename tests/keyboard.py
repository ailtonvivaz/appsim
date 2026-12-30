"""Measure native SwiftUI keyboard avoidance through the public commands."""
import unittest

from lifecycle import EngineCase, node, until


def bottom(item):
    _, y, _, height = item["frame"]
    return y + height


class SwiftUIKeyboard(EngineCase):
    def test_focused_field_avoids_keyboard_through_rotation(self):
        run = self.launch("keyboard").ready()

        def observe():
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            tree = run.call("tree")
            look = run.call("look")
            return {
                "focus": node(tree, "focus")["label"],
                "field": node(tree, "message"),
                "fixed": node(tree, "fixed"),
                "up": look["keyboardUp"],
                "safe_bottom": look["size"][1] - look["safeArea"][2],
                "key": node(tree, "appsim.keyboard.q") if look["keyboardUp"] else None,
            }

        def rotate(orientation, size):
            run.call("rotate", {"orientation": orientation}, self.client.reserve())
            until(lambda: run.call("look")["size"] == size)

        initial = observe()
        self.assertTrue(run.tap("message")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"])
        portrait = observe()
        rotate("landscape", [874, 402])
        landscape = observe()
        rotate("portrait", [402, 874])
        returned = observe()
        self.assertTrue(run.tap("appsim.keyboard.dismiss")["dispatched"])
        until(lambda: not run.call("look")["keyboardUp"])
        hidden = observe()

        # Expected edges use the default profile and the panel heights in
        # points, independently of the engine's reported keyboard frame.
        for name, state, top in [
            ("initial", initial, None),
            ("portrait", portrait, 874 - 336),
            ("landscape", landscape, 402 - 209),
            ("returned", returned, 874 - 336),
            ("hidden", hidden, None),
        ]:
            with self.subTest(phase=name, state=state):
                visible = top is not None
                self.assertEqual(state["up"], visible)
                self.assertEqual(state["focus"], "Editing" if visible else "Ready")
                self.assertAlmostEqual(bottom(state["fixed"]), state["safe_bottom"] - 16, delta=1)
                self.assertEqual(bool(state["fixed"].get("covered")), visible)
                edge = top if visible else state["safe_bottom"]
                self.assertAlmostEqual(bottom(state["field"]), edge - 16, delta=1)
                self.assertFalse(state["field"].get("covered") or state["field"].get("offscreen"))
                if visible:
                    self.assertLess(bottom(state["field"]), state["key"]["frame"][1])
        self.assertEqual(hidden["field"]["frame"], initial["field"]["frame"])
        self.assertEqual(returned["field"]["frame"], portrait["field"]["frame"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
