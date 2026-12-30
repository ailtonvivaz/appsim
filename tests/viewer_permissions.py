"""Verify simulated permission menus offscreen, then observe a real offline app."""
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

from lifecycle import CLI, ROOT, EngineCase, node, until


def setUpModule():
    global HELPER
    if not shutil.which("xcrun"):
        raise unittest.SkipTest("Viewer permission tests require Xcode command line tools.")
    for probe in (["--find", "swiftc"], ["--show-sdk-path"]):
        if subprocess.run(["xcrun", "--sdk", "macosx", *probe], capture_output=True).returncode:
            raise unittest.SkipTest("Viewer permission tests require Swift and the macOS SDK.")
    scratch = tempfile.TemporaryDirectory(prefix="appsim-permissions-")
    unittest.addModuleCleanup(scratch.cleanup)
    work = Path(scratch.name)
    HELPER = work / "viewer-permissions"
    sources = sorted(p for p in (ROOT / "viewer").glob("*.swift") if p.name != "main.swift")
    subprocess.run([
        "xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-warnings-as-errors", "-target", f"{platform.machine()}-apple-macosx14.0",
        "-module-cache-path", work / "modules", "-framework", "AppKit",
        "-framework", "AVFoundation", "-framework", "VideoToolbox",
        *sources, ROOT / "tests/viewer_checks/viewer_permissions.swift", "-o", HELPER,
    ], check=True, cwd=work, timeout=180, env=dict(os.environ, TMPDIR=str(work)))


class LocalPermissions(unittest.TestCase):
    def test_reports_menu_choices_and_stale_reads(self):
        result = subprocess.run([HELPER, "--local"], cwd=HELPER.parent, text=True,
                                capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Simulated permission menu checks passed", result.stdout)


class ViewerPermissions(EngineCase):
    def receipts(self, run):
        # A second grant of the same access can have the same visible result.
        # Count mutations in the disposable fixture's read-only test registry.
        uri = (self.root / "registry.sqlite").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True)) as db:
            rows = db.execute("SELECT state, COUNT(*) FROM operations "
                              "WHERE target=:instance AND generation=:generation GROUP BY state", run.target)
            return Counter(dict(rows))

    def exercise(self, run, mode, expected):
        run.manage("renew", ticket=self.client.reserve())
        role = "observer" if mode in ("observe", "location-observe") else "driver"
        grant = run.manage("grant", args={"role": role})["auth"]
        payload = dict(run.target, auth=grant, build=run.call("hello")["build"])
        before = self.receipts(run)
        result = subprocess.run([HELPER, CLI, mode], cwd=HELPER.parent, timeout=24,
                                input=json.dumps(payload) + "\n", text=True, capture_output=True)
        self.assertFalse(grant in result.stdout + result.stderr, "Permission test disclosed a grant")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Simulated permission menu checks passed", result.stdout)
        self.assertEqual(self.receipts(run), before + Counter(complete=expected), mode)

    def test_location_services_preserve_access_and_resume_only_with_a_new_fix(self):
        args = dict(self.inspect("location"), offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertIs(run.call("hello")["supports_location_services"], True)
        run.call("permission", {"name": "location", "value": "granted"}, self.client.reserve())
        self.assertTrue(run.tap("watch")["dispatched"])
        until(lambda: node(run.call("tree"), "action")["label"] == "watch 1")
        run.call("location", {"lat": 12, "lon": -24}, self.client.reserve())

        def check(enabled, events, counts):
            report = run.call("permissions")
            self.assertIs(report["locationServicesEnabled"], enabled)
            self.assertEqual(report["states"]["location"], "granted")
            self.assertTrue(run.call("settle", {"quiet_ms": 200})["stable"])
            tree = run.call("tree")
            self.assertEqual(node(tree, "events")["label"], events)
            self.assertEqual(tuple(map(int, node(tree, "deliveries")["label"].split())), counts)

        self.exercise(run, "location-observe", 0)
        check(True, "12.00 -24.00", (1, 0))
        self.exercise(run, "location-off", 1)
        check(False, "12.00 -24.00 | Denied", (1, 1))
        self.exercise(run, "location-on", 1)
        check(True, "12.00 -24.00 | Denied", (1, 1))
        self.exercise(run, "location-fix", 1)
        check(True, "12.00 -24.00 | Denied | -10.25 20.50", (2, 1))
        self.exercise(run, "location-stale", 1)
        check(False, "12.00 -24.00 | Denied | -10.25 20.50 | Denied", (2, 2))

    def test_pending_request_denial_change_on_return_and_reset(self):
        args = dict(self.inspect("permission-return"), offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        until(lambda: node(run.call("tree"), "callback")["label"] == "Undetermined")
        self.assertTrue(run.tap("request")["dispatched"])
        until(lambda: run.call("permissions")["waiting"] == ["location"])

        self.exercise(run, "observe", 0)
        pending = run.call("permissions")
        self.assertEqual(pending["waiting"], ["location"])
        self.assertEqual(pending["states"]["location"], "undetermined")

        self.exercise(run, "deny", 1)
        denied = run.call("permissions")
        self.assertEqual(denied["waiting"], [])
        self.assertEqual(denied["states"]["location"], "denied")
        self.assertEqual(node(run.call("tree"), "visible")["label"], "Denied")

        self.exercise(run, "recover", 3)
        current = run.call("permissions")
        self.assertEqual(current["waiting"], [])
        self.assertEqual(current["states"]["location"], "once")
        self.assertEqual(current["states"]["camera"], "undetermined")
        self.assertEqual(current["next"], "undetermined")
        self.assertEqual(run.call("lifecycle")["state"], "foreground")
        tree = run.call("tree")
        self.assertEqual(node(tree, "visible")["label"], "While in use")
        self.assertEqual(node(tree, "callback")["label"], "While in use")
        self.assertEqual(node(tree, "returns")["label"], "1")

        self.exercise(run, "reset", 1)
        self.assertEqual(run.call("permissions")["states"]["location"], "undetermined")
        self.assertTrue(run.tap("request")["dispatched"])
        until(lambda: run.call("permissions")["waiting"] == ["location"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
