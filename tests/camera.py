"""Offline synthetic camera checks via public controls and app observations.

The camera bundle exposes request, start (also pause), flip, capture and scan.
Its authorization, devices, session, position, video, interruptions, photo and
qr labels come from AVFoundation. The preview frame locates actual rendered
pixels in a screenshot. No capture or QR contents are written to disk.
"""
import json
import struct
import zlib
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until
from counter import pixel


class CameraBase(EngineCase):
    def launch_camera(self):
        args = dict(self.inspect("camera"), offline=True, synthetic_camera=True,
                    language="en-US", history=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.negotiated(run)
        self.labels(run, authorization="Undetermined", session="Idle", video="0 frames",
                    photo="No photo yet", qr="Idle", interruptions="0 / 0")
        self.state(run, authorized=False, running=False, interrupted=False, source=1,
                   qr_enabled=False, frames=0, photos=0, scans=0)
        return run

    def negotiated(self, run):
        # Never press a camera control unless the engine confirms opt-in.
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello["synthetic_camera"], True)
        self.assertTrue({"camera", "camera_source"} <= set(hello["commands"]))
        self.assertIs(run.call("camera")["available"], True)

    def labels(self, run, **expected):
        def ready():
            labels = {item.get("id"): item.get("label") for item in run.call("tree")["nodes"]}
            return all(labels.get(key) == value for key, value in expected.items())

        until(ready)

    def state(self, run, **expected):
        def matches():
            state = run.call("camera")
            self.assertEqual(set(state), {"available", "running", "interrupted", "position",
                                          "authorized", "frames", "photos", "scans", "source",
                                          "qr_enabled", "sequence"})
            return all(state[key] == value for key, value in expected.items())

        until(matches)

    def press(self, run, key):
        def ready():
            button = next((n for n in run.call("tree")["nodes"] if n.get("id") == key), None)
            return button and not any(button.get(flag) for flag in ("disabled", "offscreen", "covered"))

        until(ready)
        self.assertIs(run.tap(key)["dispatched"], True)

    def change(self, run, command, **fields):
        ticket = run.client.reserve()
        receipt = run.call(command, fields, ticket)
        self.assertEqual(set(receipt), {"dispatched", "sequence"})
        self.assertIs(receipt["dispatched"], True)
        return ticket

    def permission(self, run, value):
        self.change(run, "permission", name="camera", value=value)
        until(lambda: not run.call("permissions")["waiting"])
        self.assertEqual(run.call("permissions")["states"]["camera"], value)

    def answer(self, run, value):
        self.press(run, "request")
        until(lambda: run.call("permissions")["waiting"] == ["camera"])
        self.permission(run, value)
        self.labels(run, authorization=value.title())

    def start(self, *, view=False):
        run = self.launch_camera()
        self.answer(run, "granted")
        self.labels(run, devices="Back + Front")
        if view:
            self.press(run, "mount")
            self.labels(run, mount="UIView")
        self.press(run, "start")
        self.live(run, "Back", "blue")
        return run

    def live(self, run, position, color):
        self.state(run, authorized=True, running=True, interrupted=False, position=position.lower())
        self.labels(run, session="Running", position=position, video=f"8 frames · 720x1280 · {color}")
        self.assertGreaterEqual(run.call("camera")["frames"], 8)

    def preview(self, run, color):
        # Stay outside the reticle, QR, source lettering and status pills.
        x, y, width, height = node(run.call("tree"), "preview")["frame"]
        self.assertGreater(width, 200)
        self.assertGreater(height, 250)

        def rendered():
            shot = run.call("shot", {"scale": 1})
            r, g, b = pixel(shot["data"], int(x + width * .09), int(y + height * .28))
            return b > max(r, g) + 35 if color == "blue" else r > max(g, b) + 35

        until(rendered)

    def photo(self, run, number, color):
        self.press(run, "capture")
        # The fixture decodes the JPEG and checks the dimensions against
        # the resolved photo settings before it can publish this label.
        self.labels(run, photo=f"JPEG {number} · 720x1280 · {color}")
        self.state(run, photos=number)

    def quiet(self, run):
        # Leave several producer ticks for any unintended callback to arrive.
        def deliveries():
            report = run.call("camera")
            return tuple(report[key] for key in ("frames", "photos", "scans"))

        before = deliveries()
        self.assertTrue(run.call("settle", {"quiet_ms": 450})["stable"])
        self.assertEqual(deliveries(), before)


class Camera(CameraBase):
    def test_denial_revocation_and_new_start_require_authorization(self):
        run = self.launch_camera()
        self.answer(run, "denied")
        self.state(run, authorized=False, running=False)
        tree = run.call("tree")
        for control in ("start", "capture", "flip", "scan"):
            self.assertTrue(node(tree, control).get("disabled"), control)
        self.change(run, "camera_source", source=2, qr="while-denied")
        self.quiet(run)
        self.state(run, frames=0, photos=0, scans=0)
        self.change(run, "camera_source", source=2)
        self.permission(run, "granted")
        self.press(run, "request")
        self.labels(run, authorization="Granted", devices="Back + Front")
        self.press(run, "start")
        self.live(run, "Back", "red")
        self.permission(run, "denied")
        self.state(run, authorized=False, running=False, interrupted=False)
        self.labels(run, session="Error", authorization="Denied")
        self.change(run, "camera_source", source=1)
        self.quiet(run)
        self.permission(run, "granted")
        self.state(run, authorized=True, running=False)
        self.quiet(run)
        self.press(run, "request")
        self.labels(run, authorization="Granted", session="Idle")
        self.press(run, "start")
        self.live(run, "Back", "blue")

    def test_preview_lens_switch_jpeg_pause_and_restart(self):
        run = self.start()
        self.preview(run, "blue")
        self.photo(run, 1, "blue")
        self.press(run, "flip")
        self.live(run, "Front", "blue")
        self.change(run, "camera_source", source=2)
        self.live(run, "Front", "red")
        self.preview(run, "red")
        self.photo(run, 2, "red")
        self.press(run, "start")
        self.labels(run, session="Paused")
        self.state(run, running=False, interrupted=False)
        frames = run.call("camera")["frames"]
        self.change(run, "camera_source", source=1)
        self.quiet(run)
        self.state(run, source=1, frames=frames, photos=2, scans=0)
        self.labels(run, video="8 frames · 720x1280 · red")
        self.press(run, "start")
        self.live(run, "Front", "blue")
        self.assertGreater(run.call("camera")["frames"], frames)
        self.press(run, "flip")
        self.live(run, "Back", "blue")

    def test_one_read_per_revision_and_explicit_rearming(self):
        run = self.start()
        self.press(run, "scan")
        self.labels(run, qr="Scanning")
        self.change(run, "camera_source", source=1, qr="first-code")
        self.labels(run, qr="QR 1 · first-code")
        self.state(run, scans=1, qr_enabled=True)
        # A second valid delegate delivery while disarmed must not overwrite the first.
        args = {"source": 2, "qr": "another-code"}
        ticket = self.change(run, "camera_source", **args)
        self.state(run, scans=2)
        self.labels(run, qr="QR 1 · first-code")
        self.press(run, "scan")
        replay = run.call("camera_source", args, ticket)
        self.assertEqual(replay["state"], "complete")
        self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
        self.state(run, scans=2)
        self.labels(run, qr="Scanning")
        self.change(run, "camera_source", **args)
        self.labels(run, qr="QR 2 · another-code")
        self.state(run, scans=3)
        self.photo(run, 1, "red")
        records = [replay, self.client.manage("operation", ticket=ticket),
                   run.manage("history"), run.manage("status"), run.call("camera")]
        self.assertTrue(all(marker not in json.dumps(records) for marker in ("first-code", "another-code")))
        self.change(run, "camera_source", source=2)
        self.state(run, qr_enabled=False, scans=3)

    def test_background_interrupts_a_live_session_and_foreground_resumes(self):
        run = self.start()
        self.press(run, "scan")
        self.change(run, "app_state", value="background")
        self.state(run, running=True, interrupted=True)
        self.assertEqual([n["id"] for n in run.call("tree")["nodes"]], ["appsim.home.app"])
        frames = run.call("camera")["frames"]
        self.change(run, "camera_source", source=2, qr="resume")
        self.quiet(run)
        self.state(run, scans=0, frames=frames)
        self.assertEqual(run.call("lifecycle")["state"], "background")
        self.change(run, "app_state", value="foreground")
        self.live(run, "Back", "red")
        self.labels(run, interruptions="1 / 1", qr="QR 1 · resume")
        self.assertGreater(run.call("camera")["frames"], frames)
        self.press(run, "start")
        self.labels(run, session="Paused")
        for value in ("background", "foreground"):
            self.change(run, "app_state", value=value)
        self.quiet(run)
        self.labels(run, session="Paused", interruptions="1 / 1")

    def rejected(self, run, fields, error):
        ticket = run.client.reserve()
        with self.assertRaisesRegex(EngineError, "^" + error + "$"):
            run.call("camera_source", fields, ticket)
        self.assertEqual(run.client.manage("operation", ticket=ticket)["state"], "reserved")
        run.client.manage("cancel", ticket=ticket)

    def test_private_png_and_black_switch_in_place(self):
        run = self.start()
        self.assertIs(run.call("hello")["supports_camera_png"], True)
        def chunk(tag, data):
            return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))
        path = self.root / "private-frame.png"
        path.write_bytes(b"\x89PNG\r\n\x1a\n" +
                         chunk(b"IHDR", struct.pack(">IIBBBBB", 9, 16, 8, 2, 0, 0, 0)) +
                         chunk(b"IDAT", zlib.compress((b"\0" + b"\0\xff\0" * 9) * 16)) +
                         chunk(b"IEND", b""))
        args = dict(source="png", path=str(path))
        path.chmod(0o644)
        with self.assertRaisesRegex(EngineError, "invalid_request"):
            self.change(run, "camera_source", **args)
        path.chmod(0o600)
        link = self.root / "alias"
        link.symlink_to(path)
        with self.assertRaisesRegex(EngineError, "invalid_request"):
            self.change(run, "camera_source", source="png", path=str(link))
        self.state(run, source=1)
        ticket = self.change(run, "camera_source", **args)
        path.unlink()
        self.assertEqual(run.call("camera_source", args, ticket)["state"], "complete")
        self.state(run, source=3, qr_enabled=False, running=True)
        self.photo(run, 1, "green")
        self.change(run, "camera_source", source="off")
        self.state(run, source=0, qr_enabled=False, running=True)
        self.photo(run, 2, "neutral")
        x, y, w, h = node(run.call("tree"), "preview")["frame"]
        until(lambda: max(pixel(run.call("shot")["data"], int(x+w*.09), int(y+h*.28))) <= 5)
        self.assertNotIn(path.name, json.dumps([run.manage("history"), run.call("camera")]))

    def test_source_bounds_grants_and_generation_isolation(self):
        run = self.launch_camera()
        for fields in ({}, {"source": 0}, {"source": 3}, {"source": True}, {"source": 1.5},
                       {"source": 1, "extra": 0}, {"source": 1, "qr": None}, {"source": 1, "qr": ""},
                       {"source": 2, "qr": "a\0b"}, {"source": 1, "qr": "é" * 129}):
            self.rejected(run, fields, "invalid_request")
        reader = Client(CLI, run.manage("grant", args={"role": "observer"})["auth"])
        observer = Run(reader, run.target, self.root)
        try:
            self.rejected(observer, {"source": 2}, "denied")
            self.change(run, "camera_source", source=2, qr="é" * 128)
            self.state(observer, source=2, qr_enabled=True, frames=0)
        finally:
            observer.disconnect()
        sibling = self.launch_camera()
        self.state(sibling, source=1, qr_enabled=False)
        self.state(run, source=2, qr_enabled=True)
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda state: state["stage"] == "exited")
        until(run.observer.gone)
        args = self.inspect("camera")
        del args["name"]
        target = run.manage("relaunch", args=args, ticket=self.client.reserve())
        current = self.track(target)
        self.runs.remove(run)
        self.assertNotEqual(current.target["generation"], run.target["generation"])
        self.negotiated(current.ready())
        self.state(current, source=1, qr_enabled=False, frames=0, photos=0, scans=0)

    def test_engine_requires_opt_in_on_an_inert_counter(self):
        # Never launch the camera bundle without the explicit offline feature.
        args = self.inspect("normal")
        for value in (None, "true", 1):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(args, synthetic_camera=value), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        target = self.client.manage("launch", args=dict(args, offline=True), ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertIs(hello["synthetic_camera"], False)
        self.assertNotIn("camera_source", hello["commands"])
        self.state(run, available=False, running=False, position="none", frames=0, photos=0, scans=0)
        self.rejected(run, {"source": 1}, "unsupported")


if __name__ == "__main__":
    unittest.main(verbosity=2)
