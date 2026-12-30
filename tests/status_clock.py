"""The viewer clock follows the instance without changing app pixels."""
import time
import unittest

from lifecycle import EngineCase, until


class StatusClock(EngineCase):
    def launch_clock(self, language, profile="iphone-17-pro", enabled=True):
        args = dict(self.inspect(), profile=profile, language=language, offline=True,
                    simulated_clock=enabled)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        return self.track(target).ready()

    def time(self, run):
        geometry = run.call("geometry")["geometry"]
        self.assertTrue(geometry["visual"]["statusBarVisible"])
        return geometry["visual"].get("statusBarTime")

    def change(self, run, ms, zone="UTC", mode="fixed"):
        result = run.call("set_regional_clock", dict(mode=mode, unix_ms=ms, time_zone=zone),
                          ticket=self.client.reserve())
        self.assertTrue(result["dispatched"])

    def test_fixed_zone_dst_and_midnight_do_not_invalidate_content(self):
        run = self.launch_clock("pt-BR")
        self.assertTrue(run.call("settle", {"quiet_ms": 150})["stable"])
        self.change(run, 1_710_053_999_123, "America/New_York")
        self.assertEqual(self.time(run), "01:59")
        before = run.call("tree")
        self.assertNotIn("statusBarTime", before["geometry"]["visual"])
        self.change(run, 1_710_054_000_123, "America/New_York")
        self.assertEqual(self.time(run), "03:00")
        self.change(run, 0, "America/Sao_Paulo")
        self.assertEqual(self.time(run), "21:00")
        self.change(run, 0)
        self.assertEqual(self.time(run), "00:00")
        self.assertEqual(before["geometry"]["revision"], run.call("geometry")["geometry"]["revision"])
        self.assertTrue(run.call("tree", {"since": before["revision"]})["unchanged"])
        shot = run.call("shot", {"scale": 1})
        self.assertNotIn("statusBarTime", shot["geometry"]["visual"])

    def test_advancing_clock_and_hidden_compact_landscape(self):
        run = self.launch_clock("en-US", "iphone-compact")
        self.change(run, 0)
        self.assertEqual(self.time(run), "12:00")
        self.change(run, 13 * 3600 * 1000 + 58_000, mode="running")
        self.assertEqual(self.time(run), "1:00")
        start = time.monotonic()
        until(lambda: self.time(run) == "1:01")
        self.assertLess(time.monotonic() - start, 8)
        run.call("rotate", {"orientation": "landscape"}, ticket=self.client.reserve())
        until(lambda: not run.call("geometry")["geometry"]["visual"]["statusBarVisible"])
        self.assertNotIn("statusBarTime", run.call("geometry")["geometry"]["visual"])

    def test_legacy_and_tablet(self):
        legacy = self.launch_clock("en-US", enabled=False)
        self.assertIsNone(self.time(legacy))
        legacy.cleanup()
        self.runs.remove(legacy)
        tablet = self.launch_clock("pt-BR", "ipad-11")
        self.change(tablet, 86_399_999)
        self.assertEqual(self.time(tablet), "23:59")
        tablet.call("rotate", {"orientation": "landscape"}, ticket=self.client.reserve())
        until(lambda: tablet.call("geometry")["geometry"]["width"] == 1194)
        self.assertEqual(self.time(tablet), "23:59")


if __name__ == "__main__":
    unittest.main()
