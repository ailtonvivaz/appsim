"""Test the macOS save sheet with an isolated, offline fixture.

The default test cancels a hidden sheet. Run with --confirm to open a
visible sheet and confirm the export yourself.
"""
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, Run, center, node, until
from counter import pixel

MANUAL = __name__ == "__main__" and sys.argv[1:] == ["--confirm"]


def build_helper(work):
    if not shutil.which("xcrun"):
        raise unittest.SkipTest("The native save panel test requires Xcode command line tools.")
    for probe in (["--find", "swiftc"], ["--show-sdk-path"]):
        if subprocess.run(["xcrun", "--sdk", "macosx", *probe], capture_output=True).returncode:
            raise unittest.SkipTest("The native save panel test requires Swift and the macOS SDK.")
    # Give the visible test an unambiguous macOS application identity.
    # No app is installed or registered as a handler for any document.
    helper = work / "viewer-panel"
    if MANUAL:
        contents = work / "appsim Panel Check.app/Contents"
        helper = contents / "MacOS/viewer-panel"
        helper.parent.mkdir(parents=True)
        metadata = dict(CFBundleIdentifier="org.appsim.fixture.viewerpanel",
                        CFBundleName="appsim Panel Check", CFBundlePackageType="APPL",
                        CFBundleExecutable=helper.name, CFBundleVersion="1")
        (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
    sources = sorted(p for p in (ROOT / "viewer").glob("*.swift") if p.name != "main.swift")
    command = [
        "xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-warnings-as-errors", "-target", f"{platform.machine()}-apple-macosx14.0",
        "-module-cache-path", work / "modules", "-framework", "AppKit",
        "-framework", "AVFoundation", "-framework", "VideoToolbox",
        *sources, ROOT / "tests/viewer_checks/LivePanel.swift", "-o", helper,
    ]
    subprocess.run(command, check=True, cwd=work, timeout=180, env=dict(os.environ, TMPDIR=str(work)))
    if MANUAL:
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
                        helper.parents[2]], check=True, timeout=30, cwd=work)
    return helper


class NativePanel(EngineCase):
    def exercise(self, work, helper, env, payload, run, manual):
        mode = "--confirm" if manual else "--cancel"
        if manual:
            print("\nChoose Save within 45 seconds. Keep the temporary folder and Screenshot.png name."
                  "\nThe test verifies the file and removes it automatically.", flush=True)
        # A child service keeping a log descriptor cannot extend the deadline.
        with tempfile.TemporaryFile(dir=work) as log, subprocess.Popen(
                [helper, CLI, mode], cwd=work, env=env, stdin=subprocess.PIPE, stdout=log, stderr=log) as process:
            timed_out = False
            try:
                process.stdin.write(json.dumps(payload).encode() + b"\n")
                process.stdin.close()
                deadline = time.monotonic() + (80 if manual else 24)
                while process.poll() is None:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        timed_out = True
                        break
                    try:
                        process.wait(timeout=min(8, remaining))
                    except subprocess.TimeoutExpired:
                        if time.monotonic() < deadline:
                            run.manage("renew", ticket=self.client.reserve())
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=3)
                # The helper starts all bridges in its own process group.
                # Probe for leftovers without sending a signal to a reused ID.
                deadline = time.monotonic() + 2
                while True:
                    try:
                        os.killpg(process.pid, 0)
                    except ProcessLookupError:
                        break
                    if time.monotonic() >= deadline:
                        self.fail("Native panel left a bridge running")
                    time.sleep(0.05)
            log.seek(0)
            output = log.read().decode(errors="replace")
            self.assertFalse(payload["auth"] in output, "Panel test disclosed a grant")
            self.assertFalse("iVBORw0KGgo" in output, "Panel test disclosed a PNG")
            phases = [line for line in output.splitlines() if line.startswith("panel: ")]
            self.assertFalse(timed_out, "Panel timed out. " + " ".join(phases))
            self.assertEqual(process.returncode, 0, " ".join(phases))
            expected = "Native save panel confirmed" if manual else "Native save panel canceled"
            self.assertTrue(expected in output, "Missing panel result")

    def test_cancel_native_screenshot_sheet(self):
        self.check_sheet(manual=False)

    @unittest.skipUnless(MANUAL, "Requires a click on Save. Run tests/viewer_panel.py --confirm.")
    def test_confirm_native_screenshot_sheet(self):
        self.check_sheet(manual=True)

    def check_sheet(self, manual):
        with tempfile.TemporaryDirectory(prefix="appsim-panel-") as directory:
            work = Path(directory).resolve()
            helper = build_helper(work)
            home = work / "home"
            home.mkdir(mode=0o700)
            env = dict(os.environ, HOME=str(home), TMPDIR=str(work))
            args = dict(self.inspect("swift-uikit"), profile="iphone-15-pro", offline=True)
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
            self.assertTrue(run.tap("increment")["dispatched"])
            until(lambda: node(run.call("tree"), "count")["label"] == "1")
            self.assertTrue(run.call("settle", {"quiet_ms": 200})["stable"])
            before = run.call("geometry")["geometry"]
            run.manage("renew", ticket=self.client.reserve())
            grant = run.manage("grant", args={"role": "observer"})["auth"]
            payload = dict(run.target, auth=grant, build=args["build"])
            self.exercise(work, helper, env, payload, run, manual)

            exported = work / "output" / "Screenshot.png"
            if not manual:
                self.assertEqual(list(exported.parent.iterdir()), [])
                self.assertEqual(run.call("geometry")["geometry"]["revision"], before["revision"])
                self.assertEqual(node(run.call("tree"), "count")["label"], "1")
                return
            self.assertEqual(list(exported.parent.iterdir()), [exported])
            info = exported.lstat()
            self.assertTrue(stat.S_ISREG(info.st_mode))
            self.assertEqual(stat.S_IMODE(info.st_mode), 0o600)
            self.assertEqual(info.st_uid, os.getuid())
            png = exported.read_bytes()
            self.assertEqual(struct.unpack(">II", png[16:24]), (1179, 2556))

            # Use a fresh observer to compare the static app's original PNG
            # and geometry, then decode the saved marker independently.
            run.manage("renew", ticket=self.client.reserve())
            reader = Client(CLI, run.manage("grant", args={"role": "observer"})["auth"])
            witness = Run(reader, run.target, self.root)
            try:
                self.assertIs(witness.call("hello")["can_drive"], False)
                tree = witness.call("tree")
                shot = witness.call("shot", {"scale": 3})
            finally:
                witness.disconnect()
            self.assertEqual(tree["geometry"]["revision"], before["revision"])
            self.assertEqual(shot["geometry"]["revision"], before["revision"])
            self.assertEqual(hashlib.sha256(png).hexdigest(), shot["sha256"])
            self.assertEqual(node(tree, "count")["label"], "1")
            x, y = center(node(tree, "marker"))
            red, green, blue = pixel(png, int(x * 3), int(y * 3))
            self.assertGreater(green, max(red, blue) + 40)


if __name__ == "__main__":
    if MANUAL:
        sys.argv[1:] = ["NativePanel.test_confirm_native_screenshot_sheet"]
    unittest.main(verbosity=2)
