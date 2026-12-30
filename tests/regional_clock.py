"""Per-generation Foundation time reads, zones and isolation on the local host."""
import json
import secrets
import time
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until


APP = ROOT / "build/fixtures/regional-clock/RegionalClock.app"
NEW_YORK = "America/New_York"
# One second spans the spring daylight saving jump in New York.
BEFORE = 1_710_053_999_123
AFTER = BEFORE + 1000
MAX_MS = 7_258_118_399_999


def realtime():
    return time.time_ns() // 1_000_000


class RegionalClock(EngineCase):
    def args(self):
        inspection = self.client.manage("inspect", args={"path": str(APP)})
        return dict(path=str(APP), build=inspection["build"], name=secrets.token_hex(5))

    def start(self, enabled=True):
        args = dict(self.args(), offline=True)
        if enabled:
            args["simulated_clock"] = True
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target)
        # A cold sibling launch can outlive the first app's 30-second lease.
        # Client.wait renews only its own target.
        next_renewal = time.monotonic()

        def interactive(status):
            nonlocal next_renewal
            if time.monotonic() >= next_renewal:
                for earlier in self.runs[:-1]:
                    earlier.manage("renew", ticket=self.client.reserve())
                next_renewal = time.monotonic() + 10
            return status["health"] == "interactive"

        self.client.wait(target, interactive, limit=120)
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello.get("simulated_clock", False), enabled)
        for name in ("regional_clock", "set_regional_clock"):
            self.assertEqual(hello["commands"].count(name), int(enabled))
        self.assertEqual(hello["fidelity"].get("regional_clock"), "foundation" if enabled else None)
        return run

    def state(self, run, mode, zone, offset=None, unix_ms=None):
        begin = realtime()
        result = run.call("regional_clock")
        self.assertEqual(set(result), {"mode", "time_zone", "offset_seconds", "unix_ms", "sequence"})
        self.assertEqual(result["mode"], mode)
        self.assertEqual(result["time_zone"], zone)
        for key in ("sequence", "unix_ms", "offset_seconds"):
            self.assertIs(type(result[key]), int)
        self.assertGreater(result["sequence"], 0)
        if offset is not None:
            self.assertEqual(result["offset_seconds"], offset)
        if unix_ms is not None:
            self.assertEqual(result["unix_ms"], unix_ms)
        if mode == "real":
            self.assertLessEqual(begin, result["unix_ms"])
            self.assertLessEqual(result["unix_ms"], realtime())
        return result

    def change(self, run, **args):
        ticket = self.client.reserve()
        result = run.call("set_regional_clock", args, ticket)
        self.assertEqual(set(result), {"sequence", "dispatched"})
        self.assertIs(result["dispatched"], True)
        self.assertGreater(result["sequence"], 0)
        return ticket

    def metrics(self, run):
        tree = run.call("tree")
        result = {}
        for key in ("wall", "local", "system"):
            result.update(json.loads(node(tree, key)["value"]))
        return result

    def sample(self, run):
        # The app reads both languages after an 80 ms dispatch deadline.
        # Its raw POSIX realtime and monotonic uptime must keep advancing.
        previous = self.metrics(run)
        start = realtime()
        self.assertTrue(run.tap("refresh")["dispatched"])
        until(lambda: self.metrics(run)["samples"] > previous["samples"])
        result = self.metrics(run)
        self.assertGreaterEqual(result["uptime"] - previous["uptime"], 70)
        self.assertLessEqual(start, result["realtime"])
        self.assertLessEqual(result["realtime"], realtime())
        self.assertEqual(result["zone"], result["calendar"])
        self.assertEqual(result["offset"], result["objc_offset"])
        return result

    def verify_fixed(self, run, unix_ms, offset, local_date):
        data = self.sample(run)
        self.assertEqual(data["local_date"], local_date)
        self.assertEqual(data["offset"], offset)
        self.assertEqual(data["objc_new"], unix_ms)
        self.assertEqual(data["objc_init"], unix_ms)
        self.assertEqual(data["objc_init_future"], unix_ms + 90_000)
        for language in ("swift", "objc"):
            for call in ("date", "now", "reference"):
                self.assertEqual(data[f"{language}_{call}"], unix_ms, (language, call))
            self.assertEqual(data[f"{language}_future"], unix_ms + 90_000)
            self.assertEqual(data[f"{language}_interval"], 90_000)
        return data

    def test_fixed_spring_forward_time_zone_only_and_full_reset(self):
        run = self.start()
        baseline = self.state(run, "real", "system")
        initial = self.metrics(run)
        self.change(run, mode="fixed", unix_ms=BEFORE, time_zone=NEW_YORK)
        self.state(run, "fixed", NEW_YORK, -18000, BEFORE)
        first = self.verify_fixed(run, BEFORE, -18000, "2024-03-10 01:59:59")
        self.assertEqual(first["zone"], NEW_YORK)
        self.assertGreater(first["clock_changes"], initial["clock_changes"])
        self.assertGreater(first["zone_changes"], initial["zone_changes"])
        self.change(run, mode="fixed", unix_ms=AFTER)
        self.state(run, "fixed", NEW_YORK, -14400, AFTER)
        self.verify_fixed(run, AFTER, -14400, "2024-03-10 03:00:00")
        self.change(run, time_zone="Asia/Kolkata")
        self.state(run, "fixed", "Asia/Kolkata", 19800, AFTER)
        self.verify_fixed(run, AFTER, 19800, "2024-03-10 12:30:00")
        self.change(run, mode="real", time_zone="system")
        self.state(run, "real", "system", baseline["offset_seconds"])
        reset = self.sample(run)
        self.assertEqual(reset["zone"], initial["zone"])
        for language in ("swift", "objc"):
            self.assertLess(abs(reset[f"{language}_date"] - reset["realtime"]), 1000)

    def test_running_anchor_observer_replay_and_sibling_isolation(self):
        run = self.start()
        request = dict(mode="fixed", unix_ms=0, time_zone="UTC")
        old = self.change(run, **request)
        self.state(run, "fixed", "UTC", 0, 0)
        self.verify_fixed(run, 0, 0, "1970-01-01 00:00:00")
        sibling = self.start()
        grant = run.manage("grant", args={"role": "observer"})
        observer = Run(Client(CLI, grant["auth"]), run.target, self.root)
        try:
            self.state(run, "fixed", "UTC", 0, 0)
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("regional_clock")
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("set_regional_clock", {"mode": "real"}, observer.client.reserve())
            start = time.monotonic_ns()
            self.change(run, mode="running", unix_ms=BEFORE)
            first = self.state(run, "running", "UTC", 0)
            replay = run.call("set_regional_clock", request, old)
            self.assertEqual(replay["state"], "complete")
            data = self.sample(run)
            second = self.state(run, "running", "UTC", 0)
            elapsed = (time.monotonic_ns() - start) // 1_000_000
            self.assertGreaterEqual(first["unix_ms"], BEFORE)
            self.assertLessEqual(second["unix_ms"], BEFORE + elapsed + 2)
            for key in ("objc_date", "swift_date"):
                self.assertGreaterEqual(data[key], first["unix_ms"] + 70)
                self.assertLessEqual(data[key], second["unix_ms"])
            self.state(sibling, "real", "system")
            other = self.sample(sibling)
            self.assertLess(abs(other["swift_date"] - other["realtime"]), 1000)
            self.assertLess(abs(other["objc_date"] - other["realtime"]), 1000)
        finally:
            observer.disconnect()

    def test_invalid_settings_are_rejected_as_a_unit(self):
        run = self.start()
        self.change(run, mode="fixed", unix_ms=MAX_MS, time_zone="UTC")
        self.verify_fixed(run, MAX_MS, 0, "2199-12-31 23:59:59")
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("regional_clock", {"time_zone": "UTC"})
        for args in (
            {}, {"mode": "real", "unix_ms": 0}, {"mode": "running"},
            {"mode": "fixed", "unix_ms": True}, {"mode": "fixed", "unix_ms": 1.0},
            {"mode": "fixed", "unix_ms": -1}, {"mode": "fixed", "unix_ms": MAX_MS + 1},
            {"time_zone": "/etc/localtime"}, {"time_zone": "Etc/../UTC"},
            {"time_zone": "Etc//UTC"}, {"time_zone": "Etc/UTC\0"},
            {"mode": "real", "time_zone": "Unknown/Nowhere"},
            {"mode": "fixed", "time_zone": NEW_YORK}, {"time_zone": "GMT", "since": "x"},
        ):
            with self.subTest(args=args), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("set_regional_clock", args, self.client.reserve())
        self.state(run, "fixed", "UTC", 0, MAX_MS)

    def test_explicit_opt_in(self):
        args = self.args()
        for fields in (dict(offline=False, simulated_clock=None), dict(offline=True, simulated_clock="true"), dict(offline=True, simulated_clock=1)):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(args, **fields), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        run = self.start(enabled=False)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("regional_clock")
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("set_regional_clock", {"mode": "real"}, self.client.reserve())
        data = self.sample(run)
        self.assertLess(abs(data["swift_date"] - data["realtime"]), 1000)
        self.assertLess(abs(data["objc_date"] - data["realtime"]), 1000)


if __name__ == "__main__":
    unittest.main(verbosity=2)
