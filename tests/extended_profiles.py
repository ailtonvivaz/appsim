"""Synthetic layout profiles measured by the app, the engine and the captured pixels."""
from pathlib import Path
import plistlib
import shutil
import struct
import tempfile
from typing import NamedTuple
import unittest

from lifecycle import EngineError, ROOT, center, node, until
from counter import pixel
from fidelity import VideoCase


class Profile(NamedTuple):
    name: str
    machine: str
    points: tuple
    scale: int
    portrait: tuple
    landscape: tuple
    landscape_width: str
    tablet: bool = False


COMPACT = Profile("iphone-compact", "iPhone99,1", (375, 667), 2,
                  (20, 0, 0, 0), (0, 0, 0, 0), "compact")
LARGE = Profile("iphone-large", "iPhone99,2", (440, 956), 3,
                (62, 0, 34, 0), (0, 62, 20, 62), "regular")
TABLET = Profile("ipad-11", "iPad99,1", (834, 1194), 2,
                 (24, 0, 20, 0), (24, 0, 20, 0), "regular", True)
EDGES = ("top", "left", "bottom", "right")
APP = ROOT / "build/fixtures/visual-profile/Counter.app"


class ExtendedProfiles(VideoCase):
    def start(self, profile, path=APP):
        inspect = dict(path=str(path), profile=profile.name)
        report = self.client.manage("inspect", args=inspect)
        args = dict(inspect, build=report["build"], name="display", offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        self.assertEqual(run.call("hello")["orientations"], report["orientations"])
        return run

    def check_display(self, run, profile, landscape=False, larger=False):
        size = profile.points[::-1] if landscape else profile.points
        area = profile.landscape if landscape else profile.portrait
        until(lambda: tuple(run.call("look")["size"]) == size)
        self.assertTrue(run.call("settle", {"quiet_ms": 200})["stable"])
        tree = run.call("tree")
        geometry = tree["geometry"]
        visual = geometry["visual"]
        look = run.call("look")
        label = node(tree, "display")["label"]
        app = {k: float(v) for k, v in (pair.split("=") for pair in label.split())}
        idiom = 1 if profile.tablet else 0
        self.assertEqual((app["device"], app["trait"], look["idiom"]), (idiom,) * 3)
        self.assertEqual(look["machine"], profile.machine)
        self.assertEqual(look["model"], "iPad" if profile.tablet else "iPhone")
        self.assertEqual(visual["idiom"], "pad" if profile.tablet else "phone")
        self.assertIn(visual["titlebar"], ("hidden", "absent"))
        portrait_width = "regular" if profile.tablet else "compact"
        self.assertEqual(visual["horizontal"], profile.landscape_width if landscape else portrait_width)
        self.assertEqual(visual["vertical"], "compact" if landscape and not profile.tablet else "regular")
        self.assertEqual((geometry["width"], geometry["height"]), size)
        self.assertEqual((app["width"], app["height"]), size)
        self.assertEqual((app["pixelsX"], app["pixelsY"]),
                         tuple(n * profile.scale for n in profile.points))
        self.assertEqual((geometry["scale"], look["scale"], app["scale"], app["native"], app["display"]),
                         (profile.scale,) * 5)
        self.assertEqual(tuple(app[key] for key in EDGES), area)
        self.assertEqual(tuple(visual["safeArea"][key] for key in EDGES), area)
        self.assertEqual(tuple(look["safeArea"]), area)
        self.assertEqual(visual["statusBarHeight"], area[0])
        self.assertIs(visual["statusBarVisible"], area[0] > 0)
        self.assertEqual(app["body"], app["preferred"])
        self.assertEqual(app["body"], visual["bodyPointSize"])
        self.assertEqual(app["body"] > 17, larger)
        self.assertEqual(app["fixed"], 17)
        for identifier in ("marker", "toggle", "body"):
            x, y, width, height = node(tree, identifier)["frame"]
            self.assertGreaterEqual(x, area[1])
            self.assertGreaterEqual(y, area[0])
            self.assertLessEqual(x + width, size[0] - area[3])
            self.assertLessEqual(y + height, size[1] - area[2])
        return tree

    def check_marker(self, run, tree, scale, expected):
        x, y = center(node(tree, "marker"))
        geometry = tree["geometry"]

        def matches():
            shot = run.call("shot", {"scale": scale})
            self.assertEqual(shot["scale"], scale)
            self.assertEqual(shot["geometry"]["revision"], geometry["revision"])
            png = shot["data"]
            self.assertEqual(struct.unpack_from(">II", png, 16),
                             (geometry["width"] * scale, geometry["height"] * scale))
            return pixel(png, int(x * scale), int(y * scale)) == expected

        until(matches)

    def exercise(self, profile):
        run = self.start(profile)
        for report in (run.manage("status"), run.call("hello")):
            self.assertEqual(report["profile"], profile.name)
            self.assertEqual(report["fidelity"]["visual"], "tablet_traits" if profile.tablet else "phone_traits")
        tree = self.check_display(run, profile)
        self.check_marker(run, tree, 1, (255, 0, 0))
        # A 1× stream rounds odd pixel dimensions down to even. Its logical
        # viewport and the corresponding PNG must retain every point.
        with self.stream(run) as (proc, header):
            self.assertEqual(header["scale"], 1)
            self.assertEqual(tuple(header["points"]), profile.points)
            self.assertEqual(header["pixels"], [n & ~1 for n in profile.points])
            key, data = self.frame(proc)
            self.assertEqual(key, 1)
            if shutil.which("ffmpeg"):
                self.decode(data, header["pixels"])
        for orientation, color in (("landscape", (0, 255, 0)), ("portrait", (255, 0, 0))):
            previous = tree["geometry"]["revision"]
            self.assertTrue(run.call("rotate", {"orientation": orientation}, self.client.reserve())["dispatched"])
            tree = self.check_display(run, profile, landscape=orientation == "landscape")
            self.assertGreater(tree["geometry"]["revision"], previous)
            with self.assertRaisesRegex(EngineError, "^stale_geometry$"):
                run.call("touch", dict(x=100, y=100, revision=previous), self.client.reserve())
            self.assertTrue(run.tap("toggle")["dispatched"])
            self.check_marker(run, tree, profile.scale, color)
        self.assertTrue(run.call("text_size", {"value": "XXL"}, self.client.reserve())["dispatched"])
        self.check_display(run, profile, larger=True)
        self.assertTrue(run.call("text_size", {"value": "L"}, self.client.reserve())["dispatched"])
        self.check_display(run, profile)

    def test_compact_phone(self):
        self.exercise(COMPACT)

    def test_large_phone(self):
        self.exercise(LARGE)

    def test_regular_tablet(self):
        self.exercise(TABLET)

    def test_tablet_only_orientation_survives_relaunch(self):
        # An unrepresentable phone declaration must not prevent a tablet
        # launch or a relaunch which inherits the original tablet profile.
        temp = tempfile.TemporaryDirectory(prefix="appsim-family-", dir=self.root.parent)
        self.addCleanup(temp.cleanup)
        copy = Path(temp.name) / "Counter.app"
        shutil.copytree(APP, copy)
        plist = copy / "Info.plist"
        info = plistlib.loads(plist.read_bytes())
        key = "UISupportedInterfaceOrientations"
        info[key + "~iphone"] = ["UIInterfaceOrientationPortraitUpsideDown"]
        info[key + "~ipad"] = ["UIInterfaceOrientationLandscapeLeft"]
        plist.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        original = plist.read_bytes()
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.client.manage("inspect", args={"path": str(copy)})
        run = self.start(TABLET, copy)
        self.assertEqual(run.call("hello")["orientations"], ["landscape"])
        self.assertEqual(run.call("look")["orientation"], 4)
        self.check_display(run, TABLET, landscape=True)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("rotate", {"orientation": "portrait"}, self.client.reserve())
        run.disconnect()
        run.manage("stop")
        status = self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        args = dict(path=str(copy), build=status["build"])
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.manage("relaunch", args=dict(args, profile=COMPACT.name), ticket=self.client.reserve())
        target = run.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(run)
        again = self.track(target).ready()
        self.assertEqual(again.call("hello")["profile"], TABLET.name)
        self.check_display(again, TABLET, landscape=True)
        self.assertEqual(plist.read_bytes(), original)

    def test_unknown_profile_is_rejected_at_inspection(self):
        for invalid in ("ipad", "ipad-11 ", "iphone", None, 11, ["ipad-11"]):
            with self.subTest(profile=invalid), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("inspect", args=dict(path=str(APP), profile=invalid))
        self.assertEqual(self.client.manage("list"), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
