"""Generation-local AVAudioEngine output and MOV checks. No audio is played."""
import base64
import io
import json
import struct
import time
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until
from record_audio import Audio, START, Video, record


class Reader(unittest.TestCase):
    def test_host_clock_preserves_leading_silence_and_real_gaps(self):
        clock = Audio(10, 1, 0)

        def add(stamp, stream=1):
            clock.append(dict(id=clock.after + 1, sample_rate=48000, frames=960,
                              stream=stream, captured_seconds=stamp,
                              pcm=base64.b64encode(b"\x34\x12" * 960).decode("ascii")))

        add(10.20)
        add(10.221)  # One millisecond of delivery jitter.
        add(10.50)
        self.assertEqual(len(clock.data), 96000)
        self.assertFalse(any(clock.data[:19200]))
        self.assertEqual(clock.data[19200:23040], b"\x34\x12" * 1920)
        self.assertFalse(any(clock.data[23040:48000]))
        self.assertEqual(clock.data[48000:49920], b"\x34\x12" * 960)
        with self.assertRaisesRegex(EngineError, "multiple_audio"):
            add(10.52, 2)
        with self.assertRaisesRegex(EngineError, "overlapping_audio"):
            add(10.50)

    def test_annex_b_sync_and_static_intervals(self):
        output = io.BytesIO()
        video = Video(output, 2)
        key = START + b"\x67abc" + START + b"\x68def" + START + b"\x65data"
        video.append(key, 1, 10)
        video.append(START + b"\x41next", 0, 11.5)
        self.assertEqual([f["seconds"] for f in video.frames], [0, 1.5])
        self.assertEqual(output.getvalue(), b"\0\0\0\x05\x65data\0\0\0\x05\x41next")
        with self.assertRaisesRegex(EngineError, "format_changed"):
            video.append(key.replace(b"abc", b"xyz"), 1, 11.75)


class AudioOutput(EngineCase):
    def start(self, enabled=True):
        args = dict(self.inspect("audio-output"), offline=True, history=True)
        if enabled:
            args["capture_audio"] = True
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target)
        # Keep an earlier generation alive during a cold sibling launch.
        renew = time.monotonic()

        def interactive(status):
            nonlocal renew
            if time.monotonic() >= renew:
                for earlier in self.runs[:-1]:
                    earlier.manage("renew", ticket=self.client.reserve())
                renew = time.monotonic() + 10
            return status["health"] == "interactive"

        self.client.wait(target, interactive, limit=120)
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello.get("capture_audio", False), enabled)
        self.assertEqual(hello["fidelity"].get("audio_output"), "partial" if enabled else None)
        for cmd in ("audio_output", "audio_samples"):
            self.assertEqual(hello["commands"].count(cmd), int(enabled))
        until(lambda: any(n.get("id") == "audio-status" and n.get("label") == "Ready"
                          for n in run.call("tree")["nodes"]))
        return run

    def state(self, run):
        status = run.call("audio_output")
        self.assertEqual(set(status), {"source", "encoding", "channels", "oldest", "latest",
                                       "dropped", "skipped", "sequence"})
        self.assertEqual(status["source"], "av_audio_engine")
        self.assertEqual(status["encoding"], "pcm_s16le")
        self.assertEqual(status["channels"], 1)
        for key in ("oldest", "latest", "dropped", "skipped", "sequence"):
            self.assertIs(type(status[key]), int)
            self.assertGreaterEqual(status[key], 0)
        self.assertGreater(status["sequence"], 0)
        return status

    def finish(self, run):
        def done():
            label = node(run.call("tree"), "audio-status")["label"]
            self.assertIn(label, ("Ready", "Rendering", "Finished"))
            return label == "Finished"
        until(done, timeout=12)

    def signal(self, packets):
        samples = []
        for packet in packets:
            self.assertEqual(packet["sample_rate"], 48000)
            self.assertGreater(packet["stream"], 0)
            self.assertGreater(packet["captured_seconds"], 0)
            self.assertTrue(1 <= packet["frames"] <= 1024)
            data = base64.b64decode(packet["pcm"], validate=True)
            samples.extend(struct.unpack(f"<{packet['frames']}h", data))
        # The source has half its original amplitude after player gain.
        self.assertAlmostEqual(max(samples), 4096, delta=40)
        self.assertAlmostEqual(min(samples), -4096, delta=40)
        crossings = sum(a <= 0 < b for a, b in zip(samples, samples[1:]))
        self.assertAlmostEqual(crossings, len(samples) / 48, delta=2)

    def test_offline_opt_in_permissions_and_cursor_validation(self):
        app = self.inspect("audio-output")
        for opts in [dict(offline=False, capture_audio=None), dict(offline=True, capture_audio=None),
                     dict(offline=True, capture_audio="true"), dict(offline=True, capture_audio=1)]:
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(app, **opts), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        disabled = self.start(False)
        for cmd in ("audio_output", "audio_samples"):
            with self.assertRaisesRegex(EngineError, "^unsupported$"):
                disabled.call(cmd)
        run = self.start()
        self.assertEqual(self.state(run)["latest"], 0)
        self.assertEqual(run.call("audio_samples")["packets"], [])
        for cmd, args in [("audio_output", {"path": "file"}), ("audio_samples", {"after": -1}),
                          ("audio_samples", {"after": 1}),
                          ("audio_samples", {"limit": 0}), ("audio_samples", {"limit": 17}),
                          ("audio_samples", {"after": None}), ("audio_samples", {"limit": 1.0})]:
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call(cmd, args)
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("audio_samples", ticket=ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.client.manage("cancel", ticket=ticket)
        for role in ("observer", "driver"):
            grant = run.manage("grant", args={"role": role})["auth"]
            other = Run(Client(CLI, grant), run.target, self.root)
            try:
                if role == "observer":
                    for cmd in ("audio_output", "audio_samples"):
                        with self.assertRaisesRegex(EngineError, "^denied$"):
                            other.call(cmd)
                else:
                    self.assertEqual(self.state(other)["latest"], 0)
                    self.assertEqual(other.call("audio_samples")["packets"], [])
            finally:
                other.disconnect()

    def test_post_mix_pcm_replay_loss_and_isolation(self):
        run = self.start()
        sibling = self.start()
        self.assertIs(run.tap("audio-start")["dispatched"], True)
        until(lambda: self.state(run)["latest"] >= 12)
        page = run.call("audio_samples", {"limit": 6})
        self.assertEqual((page["after"], page["next"], page["lost"], page["more"]), (0, 6, 0, True))
        self.assertEqual([p["id"] for p in page["packets"]], list(range(1, 7)))
        self.assertEqual(len({p["stream"] for p in page["packets"]}), 1)
        self.assertTrue(all(p["frames"] == 960 for p in page["packets"]))
        times = [p["captured_seconds"] for p in page["packets"]]
        self.assertTrue(all(a < b for a, b in zip(times, times[1:])))
        self.signal(page["packets"])
        again = run.call("audio_samples", {"after": 0, "limit": 6})
        self.assertGreater(again["sequence"], page["sequence"])
        self.assertEqual(again["packets"], page["packets"])
        self.finish(run)
        state = self.state(run)
        self.assertEqual(state["skipped"], 0)
        self.assertEqual(state["latest"] + state["dropped"], 168)
        self.assertEqual(state["oldest"], state["latest"] - 127)
        stale = run.call("audio_samples", {"after": 1, "limit": 1})
        self.assertEqual(stale["lost"], state["oldest"] - 2)
        self.assertEqual(stale["next"], state["oldest"])
        self.assertTrue(stale["more"])
        tail = run.call("audio_samples", {"after": state["latest"] - 2})
        self.assertFalse(tail["more"])
        self.assertEqual(tail["next"], state["latest"])
        self.assertEqual(self.state(sibling)["latest"], 0)
        self.assertFalse(sibling.call("audio_samples")["packets"])
        for value in [run.manage("history"), run.manage("status"), run.call("hello")]:
            self.assertNotIn(page["packets"][0]["pcm"], json.dumps(value))
            self.assertNotIn('"pcm":', json.dumps(value))

    def test_mixer_tap_and_app_bus_ownership(self):
        run = self.start()
        run.tap("audio-pull")
        self.finish(run)
        self.assertGreater(self.state(run)["latest"], 0)
        self.signal(run.call("audio_samples")["packets"])
        for identifier in ("audio-app-tap", "audio-late-tap"):
            before = self.state(run)["latest"]
            run.tap(identifier)
            self.finish(run)
            self.assertEqual(self.state(run)["latest"], before)
            progress = node(run.call("tree"), "audio-progress")["label"]
            self.assertRegex(progress, r"161280 frames · [1-9][0-9]* taps")

    def test_mux_decodes_silent_fixture_without_playback(self):
        movie = self.root / "capture.mov"
        report = record(CLI, ROOT / "build/fixtures/audio-output/Counter.app", movie,
                        duration=2, tap_id="audio-start")
        self.assertEqual(report["audio_codec"], "aac")
        self.assertEqual(report["video_codec"], "h264")
        self.assertGreater(report["video_frames"], 1)
        self.assertEqual(report["sample_rate"], 48000)
        self.assertGreater(report["peak"], 1000)
        self.assertAlmostEqual(report["video_seconds"], 2, delta=.05)
        self.assertAlmostEqual(report["audio_seconds"], 2, delta=.05)
        self.assertEqual(movie.stat().st_mode & 0o777, 0o600)
        self.assertFalse(list(self.root.glob(".appsim-record-*")))
        with self.assertRaises(ValueError):
            record(CLI, ROOT / "build/fixtures/audio-output/Counter.app", movie)


if __name__ == "__main__":
    unittest.main(verbosity=2)
