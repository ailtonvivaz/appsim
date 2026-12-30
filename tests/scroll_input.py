"""Check keyboard-driven scrolling against the editor, navigation bar and pixels."""
import json
import unittest

from lifecycle import EngineCase, node, until
from counter import pixel


class ScrollInput(EngineCase):
    def exercise(self, mode, profile="iphone-17-pro"):
        width, height = (402, 874) if profile == "iphone-17-pro" else (393, 852)
        args = dict(self.inspect("scroll-input"), profile=profile, offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        self.assertIs(run.call("hello")["offline"], True)
        editor = {"never": "second", "advance": "later"}.get(mode, "first")

        def read(tree):
            return json.loads(node(tree, "measurement")["value"])

        def tap(identifier):
            self.assertTrue(run.tap(identifier)["dispatched"])

        def rotate(orientation, size):
            self.assertTrue(run.call("rotate", {"orientation": orientation},
                                     self.client.reserve())["dispatched"])
            until(lambda: run.call("look")["size"] == size)

        def observe(phase, step, focused, wide, length):
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            tree = run.call("tree")
            app = read(tree)
            look = run.call("look")
            field = node(tree, editor)
            w, h = (height, width) if wide else (width, height)
            x, y, fw, fh = app["field"]
            bar = app["bar"]
            header = bar[1] + bar[3]
            top = max(header, tree["geometry"]["visual"]["safeArea"]["top"])
            bottom = h - (209 if wide else 336) if focused else h - (21 if wide else 34)
            with self.subTest(mode=mode, profile=profile, phase=phase, measurement=app):
                self.assertEqual(app["mode"], mode)
                self.assertEqual(look["size"], [w, h])
                self.assertIs(look["keyboardUp"], focused)
                self.assertIs(app["focus"], focused)
                self.assertEqual(app["length"], length)
                self.assertGreater(bar[3], 0)
                self.assertEqual(app["changes"], 0 if mode == "passive" else step)
                expected_writes = {"clamp": step, "rotation": max(0, step - 1)}
                self.assertEqual(app["writes"], expected_writes.get(mode, 0))
                self.assertAlmostEqual(app["top"], 0, delta=1)
                expected_bottom = h - bottom if focused and mode != "passive" else 0
                self.assertAlmostEqual(app["bottom"], expected_bottom, delta=1)
                if mode == "never":
                    self.assertAlmostEqual(app["adjusted"], 0, delta=1)
                    self.assertAlmostEqual(app["offset"], 0, delta=1)
                else:
                    self.assertGreater(app["adjusted"], 0)
                if mode == "advance":
                    # The later editor was deliberately scrolled into view.
                    self.assertGreater(app["offset"], 300)
                if step and mode != "passive":
                    event = app["event"]
                    self.assertNotEqual(event["oldBottom"], event["newBottom"])
                    self.assertAlmostEqual(event["newBottom"], expected_bottom, delta=1)
                    write = mode == "clamp" or (mode == "rotation" and step > 1)
                    self.assertIs(event["wrote"], write)
                    if write:
                        # Establish an actual offset change inside the listener.
                        # The editor was fully below the adjusted top edge
                        # and became occluded before the notification returned.
                        edge = app["scroll"][1] + event["adjusted"]
                        self.assertGreaterEqual(event["fieldY"], edge - 1)
                        self.assertLess(event["prewrite"], -1)
                        self.assertAlmostEqual(event["after"], -app["top"], delta=1)
                        self.assertLess(event["afterFieldY"], edge - 1)
                        self.assertAlmostEqual(app["offset"], event["before"], delta=1)
                    else:
                        self.assertAlmostEqual(event["prewrite"], event["after"], delta=1)
                        self.assertAlmostEqual(app["offset"], event["after"], delta=1)
                # The app uses its full logical width even in landscape.
                self.assertAlmostEqual(x, 16, delta=1)
                self.assertAlmostEqual(fw, w - 32, delta=1)
                self.assertGreaterEqual(y, top - 1)
                self.assertLessEqual(y + fh, bottom + 1)
                self.assertEqual(len(field["frame"]), 4)
                for measured, observed in zip(app["field"], field["frame"]):
                    self.assertAlmostEqual(measured, observed, delta=1)
                self.assertFalse(field.get("covered") or field.get("offscreen"))
                if focused:
                    cx, cy, cw, ch = app["caret"]
                    self.assertGreater(ch, 0)
                    self.assertGreaterEqual(cx, x - 1)
                    self.assertLessEqual(cx + cw, x + fw + 1)
                    self.assertGreaterEqual(cy, max(y, top) - 1)
                    self.assertLessEqual(cy + ch, min(y + fh, bottom) + 1)
                    self.assertLessEqual(y + fh, node(tree, "appsim.keyboard.q")["frame"][1])
                    shot = run.call("shot", {"scale": 1})
                    self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
                    # Sample the field fill clear of the caret, text and rounded corners.
                    fill = pixel(shot["data"], int(x + fw * .75), int(y + fh / 2))
                    for component, expected in zip(fill, (199, 240, 230)):
                        self.assertAlmostEqual(component, expected, delta=4)
                else:
                    self.assertEqual(app["caret"], [])

        until(lambda: read(run.call("tree"))["prepared"])
        if mode != "clamp":
            tap(mode)
        observe("ready", 0, False, False, 0)
        tap(editor)
        until(lambda: run.call("look")["keyboardUp"])
        observe("show", 1, True, False, 0)
        rotate("landscape", [height, width])
        observe("rotate", 2, True, True, 0)
        tap("appsim.keyboard.q")
        until(lambda: read(run.call("tree"))["length"] == 1)
        tap("appsim.keyboard.dismiss")
        until(lambda: not run.call("look")["keyboardUp"])
        observe("hide", 3, False, True, 1)

    def test_input_stays_below_the_bar(self):
        self.exercise("clamp")

    def test_smaller_profile(self):
        self.exercise("clamp", "iphone-15-pro")

    def test_first_clamp_occurs_during_rotation(self):
        self.exercise("rotation")

    def test_no_keyboard_listener(self):
        self.exercise("passive")

    def test_no_automatic_insets(self):
        self.exercise("never")

    def test_intentional_scroll_position(self):
        self.exercise("advance")


if __name__ == "__main__":
    unittest.main(verbosity=2)
