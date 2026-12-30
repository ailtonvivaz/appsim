"""Engine-owned Home, exercised through the packaged management and control protocols."""
import secrets
import shutil
import subprocess
import time
import unittest

from fidelity import VideoCase
from lifecycle import EngineError, center, node, until
from counter import pixel

ICON = "appsim.home.app"


class Home(VideoCase):
    def set_state(self, run, value):
        run.call("app_state", {"value": value}, self.client.reserve())
        self.assertEqual(run.call("lifecycle")["state"], value)

    def home(self, run):
        tree = run.call("tree")
        self.assertFalse(tree["partial"])
        self.assertEqual([n["id"] for n in tree["nodes"]], [ICON])
        self.assertEqual(run.call("tree", {"containers": True})["nodes"], tree["nodes"])
        self.assertEqual(tree["nodes"][0]["role"], "button")
        geometry = tree["geometry"]
        self.assertEqual(geometry["screen"], "home")
        self.assertEqual(geometry, run.call("geometry")["geometry"])
        self.assertFalse(geometry["visual"]["statusBarVisible"])
        x, y = center(tree["nodes"][0])
        args = dict(x=x, y=y, revision=geometry["revision"])
        inside = run.call("hit_test", args)
        self.assertEqual(inside["revision"], tree["revision"])
        self.assertEqual(inside["hit"], {"kind": "exact", "index": 0})
        outside = dict(args, x=10, y=10)
        self.assertEqual(run.call("hit_test", outside)["hit"], {"kind": "none"})
        self.assertEqual(run.call("touch", outside, self.client.reserve())["app_state"], "background")
        self.assertEqual(run.call("lifecycle")["state"], "background")
        self.assertTrue(run.call("tree", {"since": tree["revision"]})["unchanged"])
        return tree, args

    def test_neutral_icon_tickets_and_geometry(self):
        run = self.launch().ready()
        self.assertEqual(run.call("hello")["fidelity"]["home"], "engine_screen")
        run.tap("increment")
        old = run.call("geometry")["geometry"]["revision"]
        self.set_state(run, "background")
        tree, icon = self.home(run)
        self.assertEqual(node(tree, ICON)["label"], "Counter")
        self.assertGreater(icon["revision"], old)
        with self.assertRaisesRegex(EngineError, "stale_geometry"):
            run.call("touch", dict(icon, revision=old), self.client.reserve())
        image = run.call("shot", {"scale": 2})
        self.assertEqual(image["geometry"], tree["geometry"])
        x, y, w, h = node(tree, ICON)["frame"]
        tile = pixel(image["data"], int(2*(x+w*.35)), int(2*(y+h*.35)))
        self.assertGreater(min(tile), 235)
        ticket = self.client.reserve()
        self.assertEqual(run.call("touch", icon, ticket)["app_state"], "foreground")
        self.assertEqual(run.call("lifecycle")["state"], "foreground")
        self.assertEqual(node(run.call("tree"), "count")["label"], "1")
        with self.assertRaisesRegex(EngineError, "stale_geometry"):
            run.call("touch", icon, self.client.reserve())
        self.set_state(run, "background")
        prior = run.call("touch", icon, ticket)
        self.assertEqual(prior["result"]["value"]["app_state"], "foreground")
        self.assertEqual(run.call("lifecycle")["state"], "background")

    def test_pointer_and_keyboard(self):
        run = self.launch("input").ready()
        run.tap("plain")

        def type_text(text):
            revision = run.call("geometry")["geometry"]["revision"]
            run.call("type", dict(revision=revision, text=text), self.client.reserve())

        type_text("one")
        self.set_state(run, "background")
        with self.assertRaisesRegex(EngineError, "no_focus"):
            type_text("hidden")
        tree, args = self.home(run)

        def send(phase, **extra):
            return run.call("pointer", dict(args, phase=phase, **extra), self.client.reserve())["app_state"]

        for phase in ("cancel", "move", "end"):
            args["pointer_id"] = secrets.token_hex(16)
            self.assertEqual(send("begin", tap_count=1), "background")
            if phase == "move":
                self.assertEqual(send("move", x=2, y=3), "background")
            if phase != "end":
                self.assertEqual(send("cancel" if phase == "cancel" else "end"), "background")
            else:
                self.assertEqual(send("end"), "foreground")
        self.assertEqual(run.call("lifecycle")["state"], "foreground")
        type_text("two")
        self.assertEqual(node(run.call("tree"), "mirror")["label"], "onetwo")

    def test_scroll_position_survives_return(self):
        run = self.launch("input").ready()
        tree = run.call("tree")
        x, y = center(node(tree, "scroll"))
        swipe = dict(x=x, y=y+85, to_x=x, to_y=y-85, ms=350, revision=tree["geometry"]["revision"])
        run.call("swipe", swipe, self.client.reserve())
        until(lambda: node(run.call("tree"), "scroll-state")["label"] == "scrolled")
        until(lambda: not run.call("tree").get("scrolling"))
        run.call("settle", {"quiet_ms": 500})

        def rows():
            data = run.call("shot")["data"]
            return subprocess.run(["ffmpeg", "-v", "error", "-i", "pipe:0",
                                   "-vf", f"crop=200:160:{int(x)-100}:{int(y)-80}",
                                   "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1"],
                                  input=data, stdout=subprocess.PIPE, check=True, timeout=5).stdout

        before = rows() if shutil.which("ffmpeg") else None
        self.set_state(run, "background")
        run.tap(ICON)
        self.assertEqual(node(run.call("tree"), "scroll-state")["label"], "scrolled")
        if before is not None:
            self.assertEqual(len(before), 200 * 160 * 3)
            self.assertTrue(rows() == before, "visible list rows moved")

    def test_video_sleeps_rotates_and_reconnects(self):
        run = self.launch("animated").ready()
        run.call("app_rate", {"fps": 30})
        run.call("appearance", {"value": "light"}, self.client.reserve())
        self.set_state(run, "background")
        tree, args = self.home(run)
        with self.stream(run) as (proc, header):
            key, packet = self.frame(proc)
            self.assertEqual(key, 1)
            if shutil.which("ffmpeg"):
                frame = subprocess.run(["ffmpeg", "-v", "error", "-i", "pipe:0", "-frames:v", "1",
                                        "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
                                       input=packet, stdout=subprocess.PIPE, timeout=5, check=True).stdout
                w, h = header["pixels"]
                shot = run.call("shot")["data"]
                for x, y in [(10, 10), (w//2, h//2), (w-10, h-10)]:
                    offset = 3*(y*w+x)
                    for a, b in zip(pixel(shot, x, y), frame[offset:offset+3], strict=True):
                        self.assertLess(abs(a-b), 19)
            run.call("stream_rate", {"fps": 3})
            before = run.call("stream_status")
            time.sleep(1.1)
            self.assertEqual(run.call("stream_status"), before)
            run.call("appearance", {"value": "dark"}, self.client.reserve())
            self.frame(proc)
            self.assertLess(max(pixel(run.call("shot")["data"], 10, 10)), 100)
            run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
            until(lambda: run.call("geometry")["geometry"]["width"] > 800)
            self.assertEqual(self.frame(proc)[0], 1)
        run.disconnect()
        with self.stream(run) as (proc, header):
            self.assertEqual(header["points"], [874, 402])
            self.assertEqual(self.frame(proc)[0], 1)
            tree, current = self.home(run)
            self.assertNotEqual(args["revision"], current["revision"])
            self.assertEqual(run.tap(ICON)["app_state"], "foreground")
            self.frame(proc)
        self.assertEqual(run.manage("status")["app_rate"], 30)


if __name__ == "__main__":
    unittest.main(verbosity=2)
