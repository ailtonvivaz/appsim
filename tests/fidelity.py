"""Shared behavior, negative controls and H.264 delivery on the current Mac."""
from contextlib import contextmanager
import json
import shutil
import struct
import subprocess
import threading
import time
import unittest

from lifecycle import ROOT, EngineCase, exchange, node, snapshot, until
from counter import initial_tree,observe_marker


class VideoCase(EngineCase):
    @contextmanager
    def stream(self,run):
        with self.client.process("control") as proc:
            timer = threading.Timer(12,proc.kill)
            timer.start()
            try:
                exchange(proc,2,self.client.auth,"hello",run.target)
                header = exchange(proc,2,self.client.auth,"stream",run.target)
                self.assertEqual(header["codec"],"h264")
                yield proc,header
            finally:
                timer.cancel()
                proc.kill()

    def frame(self,proc):
        size,key,stamp = struct.unpack("<IBd",proc.stdout.read(13))
        self.assertTrue(0<size<=16*1024*1024)
        self.assertGreater(stamp,0)
        data = proc.stdout.read(size)
        self.assertEqual(len(data),size)
        self.assertTrue(data.startswith(b"\0\0\0\1"))
        return key,data

    def decode(self,data,dimensions):
        image = subprocess.run(["ffmpeg","-v","error","-f","h264","-i","pipe:0","-frames:v","1",
                                "-f","image2pipe","-vcodec","ppm","pipe:1"],input=data,
                               stdout=subprocess.PIPE,check=True,timeout=6).stdout
        kind,size,max_value,pixels = image.split(b"\n",3)
        self.assertEqual((kind,max_value),(b"P6",b"255"))
        self.assertEqual(list(map(int,size.split())),dimensions)
        self.assertEqual(len(pixels),dimensions[0]*dimensions[1]*3)


class Fidelity(VideoCase):
    def verify_ui(self, mode):
        run = self.launch(mode).ready()
        initial = initial_tree(run.call)
        self.assertEqual(node(initial, "count")["label"],"0")
        self.assertTrue(node(initial, "disabled").get("disabled"))
        self.assertNotIn("fixture-password",json.dumps(initial))
        secure = node(initial,"password")
        if secure.get("secure"):
            self.assertNotIn("value",secure)
        initial,_ = observe_marker(run.call,initial,"0")
        for control in ("inert","disabled","covered"):
            self.assertTrue(run.tap(control)["dispatched"])
            full = run.call("tree")
            self.assertEqual(node(full,"count")["label"], "0", control)
            conditional = run.call("tree",{"since":full["revision"]})
            reference = run.call("tree")
            if conditional.get("unchanged"):
                self.assertIs(conditional["unchanged"], True)
                self.assertEqual(conditional["revision"], full["revision"])
                self.assertIs(full["partial"], False)
                self.assertEqual(snapshot(full), snapshot(reference))
        self.assertTrue(run.tap("increment")["dispatched"])
        until(lambda: node(run.call("tree"),"count")["label"]=="1",timeout=3)
        changed = run.call("tree",{"since":initial["revision"]})
        self.assertNotIn("unchanged",changed)
        self.assertEqual(node(changed,"count")["label"],"1")
        self.assertNotEqual(changed["revision"],initial["revision"])
        changed,(r,g,b) = observe_marker(run.call,changed,"1")
        run.disconnect()
        refreshed = run.call("tree")
        self.assertEqual(refreshed["nodes"],changed["nodes"])
        print(f"{mode} covered flag={bool(node(initial,'covered').get('covered'))} "
              f"secure flag={bool(secure.get('secure'))} marker={r}/{g}/{b}", flush=True)

    def test_swift_uikit(self):
        self.verify_ui("swift-uikit")

    def test_swiftui(self):
        self.verify_ui("swiftui")

    def test_objective_c_uikit(self):
        self.verify_ui("normal")

    @unittest.skipUnless((ROOT / "build/fixtures/react-native/Counter.app").is_dir(),
                         "optional React Native fixture has not been built")
    def test_react_native(self):
        self.verify_ui("react-native")

    def test_startup_states(self):
        stalled = self.launch("stall-on-start")
        missing = self.launch("no-surface")
        self.client.wait(stalled.target,lambda s: s["health"]=="stalled",limit=8)
        self.client.wait(missing.target,lambda s: s["health"]=="no_surface",limit=6)
        for run in [stalled,missing]:
            self.assertEqual(run.manage("status")["stage"],"starting")
            run.manage("stop")

    def test_animation_is_responsive_without_being_stable(self):
        idle = self.launch().ready()
        moving = self.launch("animated").ready()
        self.assertTrue(idle.call("settle",{"quiet_ms":200})["stable"])
        moving.call("tree")
        # Deadlines that straddle the polling period used to issue a last
        # tree read with no budget for traversal and misreport "partial".
        for budget in (374, 470, 760, 850):
            with self.subTest(timeout=budget):
                result = exchange(moving.proc, 2, self.client.auth, "settle", moving.target,
                                  {"quiet_ms": 250}, timeout_ms=budget)
                self.assertFalse(result["stable"])
                self.assertEqual(result["reason"], "timeout")
                self.assertIn("elapsed_ms", result)
        self.assertEqual(moving.manage("status")["health"],"interactive")

    @unittest.skipUnless(shutil.which("ffmpeg"), "requires a local H.264 test decoder")
    def test_video_resize_and_reconnect(self):
        run = self.launch().ready()
        with self.stream(run) as (proc,header):
            key,data = self.frame(proc)
            self.assertEqual(key,1)
            self.decode(data,header["pixels"])
            run.call("rotate",{"orientation":"landscape"},self.client.reserve())
            until(lambda: run.call("geometry")["geometry"]["width"] > header["points"][0])
            for _ in range(24):
                key,data = self.frame(proc)
                if key:
                    self.decode(data,header["pixels"][::-1])
                    break
            else:
                self.fail("no keyframe after rotation")
        with self.stream(run) as (proc,next_header):
            self.assertEqual(next_header["pixels"],header["pixels"][::-1])
            key,data = self.frame(proc)
            self.assertEqual(key,1)
            self.decode(data,next_header["pixels"])

    def test_idle_viewer_disconnect_releases_bridge(self):
        run = self.launch().ready()
        with self.stream(run) as (proc, _):
            self.frame(proc)
            proc.stdout.close()
            self.assertEqual(proc.wait(timeout=4), 0)
        until(lambda: run.call("stream_status")["state"] != "running")
        status = run.call("stream_status")
        self.assertIn(status["state"], {"reader_closed", "write_failed"})
        self.assertEqual(status["subscription"], 1)
        self.assertGreaterEqual(status["keyframes"], 1)
        self.assertEqual(node(run.call("tree"), "count")["label"], "0")

    def test_slow_viewer_isolation(self):
        run = self.launch("animated").ready()
        with self.stream(run) as (proc, _):
            self.assertEqual(proc.wait(timeout=9), 0)
            self.assertTrue(run.call("tree")["nodes"])
            run.manage("stop")
            self.client.wait(run.target,lambda s: s["stage"]=="exited",limit=5)
            until(run.observer.gone)


if __name__ == "__main__":
    unittest.main(verbosity=2)
