"""Drive the viewer's AppKit methods offscreen and observe the actual UIKit fixtures."""
from collections import Counter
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

from lifecycle import CLI, ROOT, EngineCase, center, node, until


class ViewerClicks(EngineCase):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        if not shutil.which("xcrun"):
            raise unittest.SkipTest("Viewer input tests require Xcode command line tools.")
        for probe in (["--find", "swiftc"], ["--show-sdk-path"]):
            if subprocess.run(["xcrun", "--sdk", "macosx", *probe], capture_output=True).returncode:
                raise unittest.SkipTest("Viewer input tests require Swift and the macOS SDK.")
        scratch = tempfile.TemporaryDirectory(prefix="appsim-clicks-")
        cls.addClassCleanup(scratch.cleanup)
        work = Path(scratch.name)
        cls.helper = work / "viewer-clicks"
        sources = sorted(p for p in (ROOT / "viewer").glob("*.swift") if p.name != "main.swift")
        subprocess.run([
            "xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-swift-version", "5",
            "-warnings-as-errors", "-target", f"{platform.machine()}-apple-macosx14.0",
            "-module-cache-path", work / "modules", "-framework", "AppKit",
            "-framework", "AVFoundation", "-framework", "VideoToolbox",
            *sources, ROOT / "tests/viewer_checks/LiveClicks.swift", "-o", cls.helper,
        ], check=True, cwd=work, timeout=180, env=dict(os.environ, TMPDIR=str(work)))

    def fixture(self, kind):
        args = dict(self.inspect(kind), offline=True)
        return self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()

    def receipts(self, run):
        # A single tap may have no visual effect on a double-tap recognizer.
        # Count the fixture's operations separately to catch that extra input.
        uri = (self.root / "registry.sqlite").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True)) as db:
            rows = db.execute("SELECT state, COUNT(*) FROM operations "
                              "WHERE target=:instance AND generation=:generation GROUP BY state", run.target)
            return Counter(dict(rows))

    def exercise(self, run, mode, control, expected, *, live=False):
        run.manage("renew", ticket=self.client.reserve())
        grant = run.manage("grant", args={"role": "driver"})["auth"]
        hello = run.call("hello")
        if live:
            self.assertIn("pointer", hello["commands"])
        payload = dict(run.target, auth=grant, build=hello["build"])
        x, y = center(node(run.call("tree"), control))
        before = self.receipts(run)
        path = "live" if live else "fallback"
        result = subprocess.run([self.helper, CLI, mode, str(x), str(y), path], cwd=self.helper.parent,
                                input=json.dumps(payload) + "\n", text=True, capture_output=True, timeout=23)
        self.assertFalse(grant in result.stdout + result.stderr, "Viewer input test disclosed its grant")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Local click and key checks passed", result.stdout)
        self.assertEqual(self.receipts(run), before + Counter(complete=expected), mode)

    def test_live_rapid_taps_and_double_tap(self):
        counter = self.fixture("normal")
        self.exercise(counter, "rapid", "increment", 6, live=True)
        self.assertEqual(node(counter.call("tree"), "count")["label"], "3")
        run = self.fixture("input")
        self.exercise(run, "double", "gestures", 4, live=True)
        self.assertEqual(node(run.call("tree"), "gestures")["label"], "double 1")

    def test_live_field_selection_precedes_immediate_typing(self):
        run = self.fixture("input")
        self.assertTrue(run.tap("secret")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"])
        self.exercise(run, "focus", "plain", 3, live=True)
        tree = run.call("tree")
        self.assertEqual(node(tree, "mirror")["label"], "fresh")
        self.assertEqual(node(tree, "length")["label"], "0")

    def test_live_drag_coalesces_before_lift_and_stationary_hold_renews(self):
        run = self.fixture("input")
        # Begin, first and latest drag samples, then end.
        self.exercise(run, "scroll", "scroll", 4, live=True)
        self.assertEqual(node(run.call("tree"), "scroll-state")["label"], "scrolled")
        self.exercise(run, "hold", "pad", 3, live=True)
        self.assertEqual(node(run.call("tree"), "motion")["label"], "swipes 0 holds 1")

    def test_live_edge_and_reconnect_cancel_before_a_fresh_press(self):
        run = self.fixture("input")
        for mode in ("edge", "interrupt", "press"):
            with self.subTest(mode=mode):
                self.exercise(run, mode, "delayed", 2, live=True)
                self.assertEqual(node(run.call("tree"), "delayed")["label"],
                                 "ended" if mode == "press" else "canceled")

    def test_double_tap_drag_reconnect_and_single_tap(self):
        run = self.fixture("input")
        self.exercise(run, "double", "gestures", 1)
        self.assertEqual(node(run.call("tree"), "gestures")["label"], "double 1")
        self.exercise(run, "drag", "pad", 1)
        self.assertEqual(node(run.call("tree"), "motion")["label"], "swipes 1 holds 0")
        self.exercise(run, "reconnect", "plain", 0)
        self.assertFalse(run.call("look")["keyboardUp"])
        self.exercise(run, "single", "plain", 1)
        self.assertTrue(run.call("look")["keyboardUp"])

    def test_stale_click_and_immediate_typing_cannot_edit_the_previous_field(self):
        run = self.fixture("input")
        self.assertTrue(run.tap("secret")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"])
        self.exercise(run, "stale", "plain", 0)
        tree = run.call("tree")
        self.assertEqual(node(tree, "mirror")["label"], "empty")
        self.assertEqual(node(tree, "length")["label"], "0")
        self.exercise(run, "focus", "plain", 2)
        tree = run.call("tree")
        self.assertEqual(node(tree, "mirror")["label"], "fresh")
        self.assertEqual(node(tree, "length")["label"], "0")

    def test_select_all_composed_deletion_and_return(self):
        run = self.fixture("editing")
        self.assertTrue(run.tap("veto")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"])
        self.exercise(run, "keys", "prefilled", 5)
        tree = run.call("tree")
        self.assertEqual(node(tree, "echo")["label"], "Renée")
        self.assertEqual(node(tree, "callbacks")["label"], "returns 1 submits 1")
        self.assertFalse(run.call("look")["keyboardUp"])
        self.exercise(run, "notes", "notes", 4)
        tree = run.call("tree")
        self.assertEqual(node(tree, "echo")["label"], "first↵last")
        self.assertEqual(node(tree, "callbacks")["label"], "returns 1 submits 1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
