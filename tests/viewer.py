"""Check live H.264 decoding, in-memory PNGs and explicit screenshot exports."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import tempfile
import unittest

from lifecycle import CLI, ROOT, EngineCase, center, node, until
from counter import pixel


def viewer_path():
    if override := os.environ.get("APPSIM_VIEWER"):
        return Path(override).resolve()
    sibling = CLI.with_name("appsim-viewer")
    return sibling if sibling.exists() else ROOT / "build/viewer/appsim-viewer"


class LocalViewer(unittest.TestCase):
    def test_png_export_destination(self):
        result = subprocess.run(["bash", ROOT / "tests/viewer_checks/run.sh"],
                                capture_output=True, text=True, timeout=180)
        if result.returncode == 77:
            self.skipTest(result.stderr.strip())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PNG export destination checks passed", result.stdout)

    def test_local_video_and_screenshot_checks(self):
        with tempfile.TemporaryDirectory(prefix="appsim-viewer-") as directory:
            result = subprocess.run([viewer_path(), "--self-test"], check=True, timeout=18,
                                    cwd=directory, text=True, capture_output=True)
            self.assertIn("PNG", result.stdout)
            self.assertEqual(list(Path(directory).iterdir()), [])


class Viewer(EngineCase):
    def build_helper(self, directory, option):
        tools = Path(directory) / "tools"
        build = subprocess.run(["bash", ROOT / "tests/viewer_checks/run.sh", option, tools],
                               text=True, capture_output=True, timeout=180)
        if build.returncode == 77:
            self.skipTest(build.stderr.strip())
        self.assertEqual(build.returncode, 0, build.stderr)
        return tools / "viewer-tests"

    def test_fixed_phone_disables_rotate_without_disabling_appearance(self):
        with tempfile.TemporaryDirectory(prefix="appsim-fixed-") as scratch:
            helper = self.build_helper(scratch, "--build-device")
            copy = Path(scratch) / "Counter.app"
            shutil.copytree(ROOT / "build/fixtures/swift-uikit/Counter.app", copy)
            plist = copy / "Info.plist"
            info = plistlib.loads(plist.read_bytes())
            info["UISupportedInterfaceOrientations"] = ["UIInterfaceOrientationPortrait"]
            plist.write_bytes(plistlib.dumps(info))
            build = self.client.manage("inspect", args={"path": str(copy)})["build"]
            args = dict(path=str(copy), build=build, offline=True, name="fixed")
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
            grant = run.manage("grant", args={"role": "driver"})["auth"]
            payload = dict(run.target, auth=grant, build=build)
            before = run.call("geometry")["geometry"]
            result = subprocess.run([helper, CLI, "fixed"], input=json.dumps(payload) + "\n",
                                    cwd=scratch, text=True, capture_output=True, timeout=24)
            self.assertFalse(grant in result.stdout + result.stderr, "Viewer disclosed its grant")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Device menu checks passed", result.stdout)
            look = run.call("look")
            self.assertEqual(look["style"], "dark")
            self.assertEqual(look["size"], [402, 874])
            self.assertEqual(look["geometry"]["revision"], before["revision"])

    def test_device_menu_observations_and_grants(self):
        with tempfile.TemporaryDirectory(prefix="appsim-device-") as scratch:
            helper = self.build_helper(scratch, "--build-device")
            args = dict(self.inspect("swift-uikit"), offline=True)
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
            for mode, role, style, size, phase in (
                ("apply", "driver", "dark", "XL", "background"),
                ("observe", "observer", "dark", "XL", "background"),
                ("restore", "driver", "light", "L", "foreground"),
            ):
                with self.subTest(mode=mode):
                    run.manage("renew", ticket=self.client.reserve())
                    grant = run.manage("grant", args={"role": role})["auth"]
                    payload = dict(run.target, auth=grant, build=args["build"])
                    result = subprocess.run([helper, CLI, mode], input=json.dumps(payload) + "\n",
                                            cwd=scratch, text=True, capture_output=True, timeout=24)
                    self.assertFalse(grant in result.stdout + result.stderr, "Viewer disclosed its grant")
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("Device menu checks passed", result.stdout)
                    # Verify the helper's checkmarks through the owner's separate CLI process.
                    traits = run.call("look")
                    self.assertEqual(traits["style"], style)
                    self.assertEqual(traits["text"], "UICTContentSizeCategory" + size)
                    state = run.call("lifecycle")
                    self.assertEqual(state["state"], phase)
                    self.assertIs(state["simulated"], True)
                    self.assertIs(state["processSuspended"], False)

    def test_trackpad_phases_reach_independent_app_recognizers(self):
        with tempfile.TemporaryDirectory(prefix="appsim-gestures-") as scratch:
            helper = self.build_helper(scratch, "--build-input")
            args = dict(self.inspect("input"), offline=True)
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
            grant = run.manage("grant", args={"role": "driver"})["auth"]
            payload = dict(run.target, auth=grant, build=args["build"])
            pad = node(run.call("tree"), "gestures")
            self.assertEqual(pad["label"], "idle")
            x, y = center(pad)
            for kind, delta, expected in (("expand", 1.25, "expand 1"), ("shrink", -0.6, "shrink 2"),
                                          ("rotate", -42, "rotate 3")):
                result = subprocess.run([helper, CLI, kind, str(delta), str(x), str(y)],
                                        input=json.dumps(payload) + "\n", cwd=scratch, text=True,
                                        capture_output=True, timeout=12)
                self.assertFalse(grant in result.stdout + result.stderr, "Viewer disclosed its grant")
                self.assertEqual(result.returncode, 0, kind)
                until(lambda: node(run.call("tree"), "gestures")["label"] == expected, timeout=3)

    def test_export_with_live_video_and_an_obsolete_selection(self):
        with tempfile.TemporaryDirectory(prefix="appsim-export-") as scratch:
            helper = self.build_helper(scratch, "--build-live")
            args = dict(self.inspect("swift-uikit"), profile="iphone-15-pro", offline=True)
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
            grant = run.manage("grant", args={"role": "driver"})["auth"]
            payload = dict(run.target, auth=grant, build=args["build"])
            self.assertTrue(run.tap("increment")["dispatched"])
            until(lambda: node(run.call("tree"), "count")["label"] == "1")
            self.assertTrue(run.call("settle", {"quiet_ms": 200})["stable"])
            x, y = center(node(run.call("tree"), "marker"))
            dest = Path(scratch) / "output"
            dest.mkdir(mode=0o700)
            result = subprocess.run([helper, CLI], input=json.dumps(payload) + "\n",
                                    cwd=dest, text=True, capture_output=True, timeout=20)
            self.assertFalse(grant in result.stdout + result.stderr, "Viewer output disclosed its grant")
            self.assertEqual(result.returncode, 0)
            saved = dest / "fixture.png"
            self.assertEqual(list(dest.iterdir()), [saved])
            self.assertFalse(saved.is_symlink())
            self.assertEqual(stat.S_IMODE(saved.stat().st_mode), 0o600)
            png = saved.read_bytes()
            self.assertEqual(struct.unpack(">II", png[16:24]), (1179, 2556))
            red, green, blue = pixel(png, int(x * 3), int(y * 3))
            self.assertGreater(green, max(red, blue) + 40)
            self.assertEqual(node(run.call("tree"), "count")["label"], "1")

    def check(self, run, grant, build, expected=None, png=None):
        payload = dict(run.target, auth=grant, build=build)
        # The check has no output path. Even a valid grant must not cause
        # the client to publish a capture or leave a partial file behind.
        with tempfile.TemporaryDirectory(prefix="appsim-viewer-") as directory:
            result = subprocess.run([viewer_path(), CLI, "--check"], text=True, cwd=directory,
                                    input=json.dumps(payload) + "\n", capture_output=True, timeout=25)
            self.assertEqual(list(Path(directory).iterdir()), [])
        output = result.stdout + result.stderr
        self.assertFalse(grant in output, "Viewer output disclosed its grant")
        self.assertFalse("iVBORw0KGgo" in output, "Viewer output included PNG bytes")
        if expected is None:
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("Decoded", result.stdout)
            self.assertNotIn("Verified PNG", result.stdout)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Decoded H.264 keyframe " + expected, result.stdout)
            self.assertIn("Verified PNG " + (png or expected) + " in memory", result.stdout)

        return result.stdout

    def test_status_symbols_follow_controller_style_on_an_unchanged_surface(self):
        args = dict(self.inspect("status-bar"), profile="iphone-17-pro", offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        grant = run.manage("grant", args={"role": "observer"})["auth"]
        build = run.call("hello")["build"]
        revision = run.call("geometry")["geometry"]["revision"]
        # The fixture keeps the same green strip throughout. Contrast alone
        # would always choose dark ink. The app may deliberately choose light.
        for action, expected in ((None, "dark"), ("style", "light"), ("style", "dark"),
                                 ("visibility", "hidden")):
            with self.subTest(action=action, expected=expected):
                if action:
                    self.assertTrue(run.tap(action)["dispatched"])
                self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
                self.assertEqual(run.call("geometry")["geometry"]["revision"], revision)
                output = self.check(run, grant, build, "1206 × 2622 at 3x")
                self.assertIn("Simulated status indicators: " + expected, output)

    def test_odd_width_png_survives_video_alignment_and_rotation(self):
        args = dict(self.inspect("swift-uikit"), profile="iphone-15-pro", offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        build = run.call("hello")["build"]
        grant = run.manage("grant", args={"role": "driver"})["auth"]
        # The video encoder needs an even width. PNG retains every column.
        self.check(run, grant, build, "1178 × 2556 at 3x", png="1179 × 2556 at 3x")
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("geometry")["geometry"]["height"] == 393)
        self.check(run, grant, build, "2556 × 1178 at 3x", png="2556 × 1179 at 3x")

    def test_decode_reconnect_and_refuse_unrelated_bootstrap(self):
        run = self.launch("swift-uikit").ready()
        build = run.call("hello")["build"]
        grant = run.manage("grant", args={"role": "driver"})["auth"]
        self.check(run, grant, "0" * 64)
        self.check(run, "0" * 64, build)
        self.check(run, grant, build, "1206 × 2622 at 3x")
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("geometry")["geometry"]["width"] == 874)
        self.check(run, grant, build, "2622 × 1206 at 3x")
        self.assertTrue(run.tap("increment")["dispatched"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
