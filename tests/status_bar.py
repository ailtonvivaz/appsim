"""Compare UIKit's status bar with the phone profile and unadorned PNG."""
import json
import unittest

from lifecycle import EngineCase, node, until
from counter import pixel


class StatusBar(EngineCase):
    def assert_style(self, visual, expected):
        if expected is None:
            self.assertNotIn("statusBarStyle", visual)
        else:
            self.assertIs(visual["statusBarVisible"], True)
            self.assertEqual(visual["statusBarStyle"], expected)

    def check_profile(self, profile, width, height, top):
        args = dict(self.inspect("status-bar"), profile=profile, offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertIs(run.call("hello")["offline"], True)

        def rotate(orientation, size):
            result = run.call("rotate", {"orientation": orientation}, self.client.reserve())
            self.assertTrue(result["dispatched"])
            until(lambda: run.call("look")["size"] == size)

        def observe(phase, requested=False, overlay=False, landscape=False, style="automatic"):
            self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
            tree = run.call("tree")
            app = json.loads(node(tree, "measurement")["value"])
            look = run.call("look")
            visual = tree["geometry"]["visual"]
            shot = run.call("shot", {"scale": 1})
            size = [height, width] if landscape else [width, height]
            area = [0, top, 20, top] if landscape else [top, 0, 34, 0]
            colors = [pixel(shot["data"], x, area[0] // 2)
                      for x in (40, size[0] // 2, size[0] - 40)]
            with self.subTest(profile=profile, phase=phase, app=app):
                self.assertIs(app["key"], True)
                self.assertIs(app["delegated"], True)
                self.assertIs(app["delegatedStyle"], True)
                self.assertEqual(app["requestedStyle"], style)
                self.assertIs(app["requestedHidden"], requested)
                self.assertIs(app["overlay"], overlay)
                self.assertEqual(look["size"], size)
                self.assertEqual(app["safeArea"], area)
                self.assertEqual(look["safeArea"], area)
                self.assertEqual([visual["safeArea"][e] for e in ("top", "left", "bottom", "right")], area)
                self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
                self.assertEqual(colors, [(0, 255, 0)] * 3)
                self.assertTrue(app["managerClass"])
                # The simulated portrait region follows the profile. A hidden
                # bar has no logical frame even when the top inset is nonzero.
                hidden = requested or landscape
                frame = [0, 0, 0, 0] if hidden else [0, 0, width, top]
                self.assertEqual(app["frame"], frame)
                self.assertIs(app["hidden"], hidden)
                self.assertEqual(visual["statusBarHeight"], frame[3])
                self.assertIs(visual["statusBarVisible"], not hidden)
                self.assertEqual(look["statusBar"], frame[3])
                self.assertEqual(shot["geometry"]["visual"]["statusBarHeight"], frame[3])
                for value in (visual, shot["geometry"]["visual"], run.call("geometry")["geometry"]["visual"]):
                    self.assert_style(value, None if hidden else style)

        observe("initial")
        self.assertTrue(run.tap("style")["dispatched"])
        observe("light", style="light")
        self.assertTrue(run.tap("present")["dispatched"])
        self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
        page = run.call("tree")
        self.assertFalse(node(page, "dismiss").get("covered"))
        shot = run.call("shot", {"scale": 1})
        for visual in (page["geometry"]["visual"], shot["geometry"]["visual"]):
            self.assert_style(visual, "dark")
            self.assertEqual(visual["statusBarHeight"], top)
        self.assertEqual(pixel(shot["data"], width // 2, top // 2), (0, 255, 0))
        self.assertTrue(run.tap("dismiss")["dispatched"])
        observe("restored", style="light")
        self.assertTrue(run.tap("overlay")["dispatched"])
        observe("overlay", overlay=True, style="light")
        self.assertTrue(run.tap("overlay")["dispatched"])
        self.assertTrue(run.tap("visibility")["dispatched"])
        observe("hidden", requested=True, style="light")
        self.assertTrue(run.tap("style")["dispatched"])
        observe("hidden-style-change", requested=True, style="dark")
        rotate("landscape", [height, width])
        observe("hidden-landscape", requested=True, landscape=True, style="dark")
        rotate("portrait", [width, height])
        observe("hidden-return", requested=True, style="dark")
        self.assertTrue(run.tap("visibility")["dispatched"])
        observe("shown", style="dark")
        rotate("landscape", [height, width])
        observe("landscape", landscape=True, style="dark")
        rotate("portrait", [width, height])
        observe("returned", style="dark")
        self.assertTrue(run.tap("style")["dispatched"])
        observe("automatic")

    def test_default_profile(self):
        self.check_profile("iphone-17-pro", 402, 874, 62)

    def test_smaller_profile(self):
        self.check_profile("iphone-15-pro", 393, 852, 59)

    def test_bundle_preferences_override_controller_requests(self):
        args = dict(self.inspect("status-bar-plist"), profile="iphone-17-pro", offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        for action, style, hidden in ((None, "automatic", False), ("style", "light", False),
                                      ("style", "dark", False), ("visibility", "dark", True)):
            if action:
                self.assertTrue(run.tap(action)["dispatched"])
            self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
            tree = run.call("tree")
            app = json.loads(node(tree, "measurement")["value"])
            self.assertEqual(app["requestedStyle"], style)
            self.assertIs(app["requestedHidden"], hidden)
            self.assertIs(app["hidden"], False)
            self.assertEqual(app["frame"], [0, 0, 402, 62])
            self.assert_style(tree["geometry"]["visual"], "light")


if __name__ == "__main__":
    unittest.main(verbosity=2)
