"""Exercise the Foundation-only PCM writer in isolated temporary directories."""
import math
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
import wave


ROOT = Path(__file__).resolve().parents[1]
RATE = 48000


class MicrophoneWave(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory(prefix="appsim-wave-")
        cls.addClassCleanup(scratch.cleanup)
        cls.root = Path(scratch.name).resolve()
        cls.program = cls.root / "check"
        subprocess.run([
            "xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-O2", "-Wall",
            "-Wextra", "-Werror", "-framework", "Foundation", ROOT / "native/microphone_wave.m",
            ROOT / "native/permission_store.m", ROOT / "native/state_file.m",
            ROOT / "tests/microphone_wave.m", "-o", cls.program,
        ], check=True, timeout=60)

    def check(self, case):
        base = self.root / case
        result = subprocess.run([self.program, case, base], check=True, timeout=20,
                                text=True, stdout=subprocess.PIPE)
        return base / "home/tmp", result.stdout

    def test_signed_mono_pcm_restarts_at_zero_and_drives_both_meters(self):
        directory, readings = self.check("wave")

        def read(name, frames):
            path = directory / name
            with wave.open(str(path), "rb") as wav:
                self.assertEqual(wav.getparams()[:5], (1, 2, RATE, frames, "NONE"))
                data = wav.readframes(frames)
                self.assertEqual(len(data), frames * 2)
                self.assertEqual(wav.readframes(1), b"")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            return data

        full = read("full.wav", 60 * RATE)
        self.assertEqual(read("one.wav", 1), b"\x4c\xff")
        self.assertTrue(full.startswith(read("short.WAV", RATE + 4097)))
        self.assertEqual(full[:RATE * 2], full[RATE * 2:RATE * 4])
        for index, expected in ((0, -180), (48, 0), (96, 186), (144, 0), (24000, -1800)):
            self.assertEqual(struct.unpack_from("<h", full, 2 * index)[0], expected, index)

        def db(amplitude):
            return 20 * math.log10(amplitude / 32768) if amplitude else -160

        # Recompute 50 ms RMS and peak from the saved bytes, including
        # partial windows and crossings of both the chunk and period edges.
        checked = set()
        for line in readings.splitlines():
            frame, average, peak = line.split()
            frame = int(frame)
            checked.add(frame)
            count = min(frame, RATE // 20)
            samples = struct.unpack_from(f"<{count}h", full, 2 * (frame - count))
            rms = math.sqrt(sum(x * x for x in samples) / count) if count else 0
            self.assertAlmostEqual(float(average), db(rms), delta=.0001, msg=frame)
            self.assertAlmostEqual(float(peak), db(max(map(abs, samples), default=0)), delta=.0001, msg=frame)
        self.assertTrue({0, 1, 2399, 2400, 2401, 4097, RATE + 1, RATE * 60} <= checked)

    def test_names_links_and_ownership(self):
        self.check("paths")

    def test_pinned_directory_and_replaced_destination(self):
        self.check("replacement")

    def test_interrupted_write_and_revocation_preserve_previous_wave(self):
        self.check("permission")

    def test_publication_limit_and_slot_reuse(self):
        self.check("limit")


if __name__ == "__main__":
    unittest.main(verbosity=2)
