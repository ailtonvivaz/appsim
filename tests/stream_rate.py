"""Control v2 pacing on the packaged producer and its real H.264 socket."""
import shutil
import struct
import subprocess
import time
import unittest

from fidelity import VideoCase
from lifecycle import Client, EngineError, Run, center, node


class StreamRate(VideoCase):
    def test_contract(self):
        run = self.launch().ready()
        self.assertIn("stream_rate", run.call("hello")["commands"])
        for args in [{}, {"fps": 1, "scale": 1}] + [
            {"fps": value} for value in [-1, 61, 1.5, True, "1", None]
        ]:
            with self.assertRaisesRegex(EngineError, "invalid_request"):
                run.call("stream_rate", args)
        with self.assertRaisesRegex(EngineError, "invalid_request"):
            run.call("stream_rate", {"fps": 1}, self.client.reserve())
        for role in ("driver", "observer"):
            grant = run.manage("grant", args={"role": role})
            reader = Run(Client(self.client.executable, grant["auth"]), run.target, self.root)
            try:
                if role == "observer":
                    with self.assertRaisesRegex(EngineError, "denied"):
                        reader.call("stream_rate", {"fps": 1})
                else:
                    for fps in (60, 0, 1):
                        self.assertEqual(reader.call("stream_rate", {"fps": fps}), {"fps": fps})
            finally:
                reader.disconnect()
        self.assertEqual(run.call("stream_status")["state"], "idle")

    def test_resume_and_reset(self):
        run = self.launch("animated").ready()
        with self.stream(run) as (proc, _):
            run.call("stream_rate", {"fps": 1})
            self.frame(proc)
            self.frame(proc)
            start = time.monotonic()
            run.call("stream_rate", {"fps": 0})
            key, _ = self.frame(proc)
            self.assertLess(time.monotonic() - start, 0.8)
            self.assertEqual(key, 0)
            self.assertEqual(run.call("stream_status")["subscription"], 1)
            run.call("stream_rate", {"fps": 1})
        with self.stream(run) as (proc, _):
            self.frame(proc)
            start = time.monotonic()
            self.frame(proc)
            self.assertLess(time.monotonic() - start, 0.8)
            self.assertEqual(run.call("stream_status")["subscription"], 2)

    def test_reads_keep_idle_sampling(self):
        run = self.launch().ready()
        with self.stream(run) as (proc, _):
            self.frame(proc)
            time.sleep(2)
            before = run.call("stream_status")
            end = time.monotonic() + 1
            while time.monotonic() < end:
                for cmd in ("tree", "geometry", "hello", "stream_status", "look"):
                    run.call(cmd)
                time.sleep(0.03)
            after = run.call("stream_status")
            self.assertGreater(after["unchanged"], before["unchanged"])
            self.assertLessEqual(after["unchanged"] - before["unchanged"], 6)

    @unittest.skipUnless(shutil.which("ffmpeg"), "requires a local H.264 decoder")
    def test_wakes_and_final_pixels(self):
        run = self.launch().ready()
        tree = run.call("tree")
        x, y = center(node(tree, "marker"))
        with self.stream(run) as (proc, header):
            run.call("stream_rate", {"fps": 1})

            def read():
                size, key, stamp = struct.unpack("<IBd", proc.stdout.read(13))
                return stamp, proc.stdout.read(size)

            first, data = read()
            # Drain any startup frame before testing two changes in one interval.
            run.tap("increment")
            middle, packet = read()
            data += packet
            run.tap("increment")
            for _ in range(3):
                run.tap("inert")
            last, packet = read()
            self.assertGreaterEqual(last - middle, 1)
            self.assertGreater(middle, first)
            pixels = subprocess.run(
                ["ffmpeg", "-v", "error", "-f", "h264", "-i", "pipe:0",
                 "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
                input=data + packet, stdout=subprocess.PIPE, check=True, timeout=5
            ).stdout
            width, height = header["pixels"]
            offset = (int(y) * width + int(x)) * 3
            frames = [pixels[i:i+3] for i in range(offset, len(pixels), width * height * 3)]
            self.assertEqual([rgb.index(max(rgb)) for rgb in frames], [0, 1, 2])


if __name__ == "__main__":
    unittest.main(verbosity=2)
