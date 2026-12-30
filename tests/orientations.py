"""Phone layout declarations on disposable copies of owned simulator apps."""
from pathlib import Path
import plistlib
import shutil
import struct
import tempfile
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until


KEY = "UISupportedInterfaceOrientations"
PORTRAIT = "UIInterfaceOrientationPortrait"
LEFT = "UIInterfaceOrientationLandscapeLeft"
RIGHT = "UIInterfaceOrientationLandscapeRight"


class PhoneRotation(EngineCase):
    def bundle(self, fixture, declarations):
        temp = tempfile.TemporaryDirectory(prefix="appsim-portrait-", dir=self.root.parent)
        self.addCleanup(temp.cleanup)
        copy = Path(temp.name) / "Counter.app"
        shutil.copytree(ROOT / "build/fixtures" / fixture / "Counter.app", copy)
        plist = copy / "Info.plist"
        contents = plistlib.loads(plist.read_bytes())
        contents.update(declarations)
        plist.write_bytes(plistlib.dumps(contents, fmt=plistlib.FMT_BINARY))
        return {"path": str(copy)}

    def prepared(self, fixture, declarations, expected, name="screen"):
        args = self.bundle(fixture, declarations)
        report = self.client.manage("inspect", args=args)
        self.assertEqual(report["orientations"], expected)
        args.update(name=name, build=report["build"], offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertEqual(run.call("hello")["orientations"], expected)
        return run

    def rejected(self, run, orientation):
        baseline = run.call("geometry")["geometry"]
        ticket = run.client.reserve()
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("rotate", {"orientation": orientation}, ticket)
        # Declared layout is known before operation admission.
        self.assertEqual(run.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.assertEqual(run.client.manage("cancel", ticket=ticket)["state"], "canceled")
        self.assertEqual(run.call("geometry")["geometry"], baseline)

    def test_portrait_phone_does_not_inherit_tablet_landscape(self):
        run = self.prepared("keyboard", {KEY: [PORTRAIT], KEY + "~ipad": [PORTRAIT, LEFT, RIGHT]},
                            ["portrait"])
        driver = Run(Client(CLI, run.manage("grant", args={"role": "driver"})["auth"]),
                     run.target, self.root)
        try:
            self.assertEqual(driver.call("hello")["orientations"], ["portrait"])
            self.assertTrue(driver.tap("message")["dispatched"])
            until(lambda: run.call("look")["keyboardUp"])
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            before = run.call("tree")
            self.rejected(driver, "landscape")
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            after = run.call("tree")
            self.assertEqual(before["geometry"], after["geometry"])
            self.assertEqual(node(after, "focus")["label"], "Editing")
            for key in ("message", "appsim.keyboard.q"):
                element = node(after, key)
                self.assertFalse(element.get("covered") or element.get("offscreen"))
                self.assertEqual(element["frame"], node(before, key)["frame"])
            self.assertEqual(run.call("look")["size"], [402, 874])
            self.assertTrue(driver.tap("appsim.keyboard.dismiss")["dispatched"])
        finally:
            driver.disconnect()

    def test_landscape_only_launch_uses_the_requested_side(self):
        for side, orientation in [(LEFT, 4), (RIGHT, 3)]:
            with self.subTest(side=side):
                run = self.prepared("swift-uikit", {KEY: [PORTRAIT], KEY + "~iphone": [side]},
                                    ["landscape"], name="fixed-" + str(orientation))
                look = run.call("look")
                self.assertEqual(look["size"], [874, 402])
                self.assertEqual(look["orientation"], orientation)
                self.assertEqual(look["safeArea"], [0, 62, 20, 62])
                self.rejected(run, "portrait")
                self.assertTrue(run.tap("increment")["dispatched"])
                self.assertEqual(node(run.call("tree"), "count")["label"], "1")
                png = run.call("shot", {"scale": 3})["data"]
                self.assertEqual(struct.unpack(">II", png[16:24]), (2622, 1206))

    def test_rotatable_app_with_only_left_landscape(self):
        run = self.prepared("swift-uikit", {KEY: [LEFT, PORTRAIT]}, ["portrait", "landscape"])
        self.assertEqual(run.call("look")["orientation"], 1)
        for value, side, size in [("landscape", 4, [874, 402]), ("portrait", 1, [402, 874])]:
            reply = run.call("rotate", {"orientation": value}, self.client.reserve())
            self.assertTrue(reply["dispatched"])
            until(lambda: run.call("look")["size"] == size)
            self.assertEqual(run.call("look")["orientation"], side)

    def test_no_supported_axis_is_reported_before_launch(self):
        for raw, code in ((["UIInterfaceOrientationPortraitUpsideDown"], "unsupported"),
                          ([], "unsupported"), (False, "invalid_build")):
            args = self.bundle("swift-uikit", {KEY: raw})
            with self.subTest(raw=raw), self.assertRaisesRegex(EngineError, "^" + code + "$"):
                self.client.manage("inspect", args=args)
        self.assertEqual(self.client.manage("list"), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
