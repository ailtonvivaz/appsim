"""Late VideoToolbox completion tests. Requires a debug engine with test-hooks."""
from contextlib import contextmanager
import shutil
import time
import unittest

from fidelity import VideoCase
from lifecycle import node, until


class EncoderTimeout(VideoCase):
    @contextmanager
    def delay(self, run, filename="delay-encoder"):
        marker = self.root / "instances" / run.target["instance"] / "state" / filename
        marker.touch(exist_ok=False)
        try:
            yield
        finally:
            marker.unlink(missing_ok=True)

    @unittest.skipUnless(shutil.which("ffmpeg"), "requires a local H.264 test decoder")
    def test_resume_at_independently_decodable_keyframe(self):
        run = self.launch().ready()
        with self.stream(run) as (proc, header):
            self.assertEqual(self.frame(proc)[0], 1)
            with self.delay(run):
                self.assertTrue(run.tap("increment")["dispatched"])
                until(lambda: run.call("stream_status")["timeouts"] >= 1, timeout=4)
                interrupted = run.call("stream_status")
                self.assertEqual(interrupted["state"], "running")
            # The first frame was already consumed. Drain any in-flight frames
            # from before the timeout and decode the next one on its own.
            self.assertLessEqual(interrupted["frames"], 100)
            for _ in range(interrupted["frames"] - 1):
                self.frame(proc)
            key, data = self.frame(proc)
            self.assertEqual(key, 1)
            self.decode(data, header["pixels"])
            status = run.call("stream_status")
            self.assertEqual((status["subscription"], status["state"]), (1, "running"))
            self.assertIn(status["timeouts"], (1, 2))
            self.assertEqual(status["timeouts"], status["restarts"])
            self.assertGreaterEqual(status["keyframes"], 2)
            self.assertEqual(node(run.call("tree"), "count")["label"], "1")

    @unittest.skipUnless(shutil.which("ffmpeg"), "requires a local H.264 test decoder")
    def test_late_update_recovers_before_the_cold_start_budget(self):
        run = self.launch().ready()
        with self.stream(run) as (proc, header):
            self.assertEqual(self.frame(proc)[0], 1)
            # An update delayed by 650 ms used to arrive as a delta. It
            # should trigger recovery. Inspect the producer decision so the
            # test stays independent of how quickly the reader is scheduled.
            with self.delay(run, "late-encoder-update"):
                self.assertTrue(run.tap("increment")["dispatched"])
                until(lambda: run.call("stream_status")["restarts"] >= 1, timeout=4)
            for _ in range(100):
                key, data = self.frame(proc)
                if key:
                    self.decode(data, header["pixels"])
                    break
            else:
                self.fail("no keyframe after late update")
            # The late signal must not complete a frame from the new encoder.
            time.sleep(0.7)
            previous = run.call("stream_status")
            self.assertTrue(run.tap("increment")["dispatched"])
            self.assertEqual(node(run.call("tree"), "count")["label"], "2")
            until(lambda: run.call("stream_status")["frames"] > previous["frames"])
            run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
            until(lambda: run.call("geometry")["geometry"]["width"] > header["points"][0])
            for _ in range(100):
                key, data = self.frame(proc)
                if key:
                    self.decode(data, header["pixels"][::-1])
                    break
            else:
                self.fail("no keyframe after recovery and rotation")
            status = run.call("stream_status")
            self.assertEqual((status["subscription"], status["state"]), (1, "running"))
            self.assertGreaterEqual(status["keyframes"], 3)
            self.assertEqual(status["timeouts"], status["restarts"])

    def test_three_late_completions_end_only_the_subscription(self):
        run = self.launch().ready()
        with self.delay(run), self.stream(run) as (proc, _):
            self.assertEqual(proc.stdout.read(1), b"")
            self.assertEqual(proc.wait(timeout=6), 0)
            status = run.call("stream_status")
            self.assertEqual((status["state"], status["frames"]), ("encode_timeout", 0))
            self.assertEqual((status["timeouts"], status["restarts"]), (3, 2))
        with self.stream(run) as (proc, _):
            self.assertEqual(self.frame(proc)[0], 1)
            status = run.call("stream_status")
            self.assertEqual((status["subscription"], status["state"]), (2, "running"))
            self.assertEqual((status["timeouts"], status["restarts"]), (0, 0))
            self.assertTrue(run.tap("increment")["dispatched"])
            self.assertEqual(node(run.call("tree"), "count")["label"], "1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
