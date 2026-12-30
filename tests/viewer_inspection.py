"""Check that Option-click observes a real offline app without driving it."""
from contextlib import closing
import json
import os
from pathlib import Path
import platform
import shutil
import sqlite3
import subprocess
import tempfile
import unittest

from lifecycle import CLI, ROOT, EngineCase, node


class ViewerInspection(EngineCase):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        if not shutil.which("xcrun") or any(
            subprocess.run(["xcrun", "--sdk", "macosx", *probe], capture_output=True).returncode
            for probe in (["--find", "swiftc"], ["--show-sdk-path"])
        ):
            raise unittest.SkipTest("Viewer inspection requires Swift and the macOS SDK.")
        scratch = tempfile.TemporaryDirectory(prefix="appsim-inspection-")
        cls.addClassCleanup(scratch.cleanup)
        work = Path(scratch.name)
        cls.helper = work / "viewer-inspection"
        sources = sorted(p for p in (ROOT / "viewer").glob("*.swift") if p.name != "main.swift")
        subprocess.run([
            "xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-swift-version", "5",
            "-warnings-as-errors", "-target", f"{platform.machine()}-apple-macosx14.0",
            "-module-cache-path", work / "modules", "-framework", "AppKit",
            "-framework", "AVFoundation", "-framework", "VideoToolbox",
            *sources, ROOT / "tests/viewer_checks/LiveInspection.swift", "-o", cls.helper,
        ], check=True, cwd=work, timeout=180, env=dict(os.environ, TMPDIR=str(work)))

    def operations(self):
        # Include unbound reservations. A read should not request a ticket
        # even if an observer would be denied before dispatching a touch.
        uri = (self.root / "registry.sqlite").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True)) as db:
            return dict(db.execute("SELECT state, COUNT(*) FROM operations GROUP BY state"))

    def inspect_screen(self, role, profile, size):
        args = dict(self.inspect("accessibility"), offline=True, profile=profile)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertIn("hit_test", hello["commands"])
        self.assertTrue(run.call("settle", {"quiet_ms": 150})["stable"])
        before = run.call("tree", {"containers": True})
        self.assertFalse(before["partial"])
        self.assertEqual((before["geometry"]["width"], before["geometry"]["height"]), size)
        self.assertTrue(node(before, "secret")["secure"])
        self.assertEqual(node(before, "row-count")["label"], "Count 0")
        self.assertFalse(run.call("look")["keyboardUp"])
        grant = run.manage("grant", args={"role": role})["auth"]
        payload = dict(run.target, auth=grant, build=hello["build"])
        operations = self.operations()
        result = subprocess.run([self.helper, CLI, role], cwd=self.helper.parent, timeout=30,
                                input=json.dumps(payload) + "\n", text=True, capture_output=True)
        output = result.stdout + result.stderr
        for marker in (grant, *run.target.values(), "canary", "Password", "Adjust count", "Rename group"):
            self.assertFalse(marker in output, "Inspection helper disclosed app or session data")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "Offscreen inspection checks passed")
        self.assertEqual(self.operations(), operations)
        after = run.call("tree", {"containers": True, "since": before["revision"]})
        self.assertIs(after.get("unchanged"), True)
        self.assertEqual(after["revision"], before["revision"])
        self.assertFalse(run.call("look")["keyboardUp"])

    def adjust_screen(self, role, direction):
        args = dict(self.inspect("adjustable"), offline=True, profile="iphone-17-pro")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertIn("adjust", hello["commands"])
        self.assertTrue(run.call("settle", {"quiet_ms": 150})["stable"])
        initial = run.call("tree")
        tokens = [v["adjustment"] for v in initial["nodes"] if "adjustment" in v]
        self.assertEqual(len(tokens), 2)
        grant = run.manage("grant", args={"role": role})["auth"]
        payload = dict(run.target, auth=grant, build=hello["build"])
        expected = self.operations()
        result = subprocess.run([self.helper, CLI, role, direction], cwd=self.helper.parent, timeout=30,
                                input=json.dumps(payload) + "\n", text=True, capture_output=True)
        for marker in (grant, *run.target.values(), *tokens, "Quantity", "Bonus"):
            self.assertFalse(marker in result.stdout + result.stderr, "Inspection disclosed app data")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "Offscreen inspection checks passed")
        driver = role == "driver"
        if driver:
            expected["complete"] = expected.get("complete", 0) + 1
        self.assertEqual(self.operations(), expected)
        after = run.call("tree")
        self.assertEqual(node(after, "calls")["label"], "1" if driver else "0")
        self.assertEqual(node(after, "taps")["label"], "0")
        self.assertEqual(node(after, "quantity")["value"], "2" if driver and direction == "increment" else "1")
        bonus, = [v for v in after["nodes"] if v.get("label") == "Bonus"]
        self.assertEqual(bonus["value"], "0" if driver and direction == "decrement" else "1")

    def test_increment_inspected_control_once(self):
        self.adjust_screen("driver", "increment")

    def test_decrement_grouped_element_once(self):
        self.adjust_screen("driver", "decrement")

    def test_observer_inspects_without_adjustment_buttons(self):
        self.adjust_screen("observer", "increment")

    def test_option_click_with_input_permission_does_not_send_input(self):
        self.inspect_screen("driver", "iphone-17-pro", (402, 874))

    def test_read_only_inspection_uses_the_smaller_screen(self):
        self.inspect_screen("observer", "iphone-15-pro", (393, 852))


if __name__ == "__main__":
    unittest.main(verbosity=2)
