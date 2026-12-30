"""Observe SwiftUI's own timer decisions during simulated app transitions."""

from datetime import datetime
import time
import unittest

from lifecycle import EngineCase


class Heartbeat(EngineCase):
    def read(self):
        if time.monotonic() >= self.next_renewal:
            self.app.manage("renew", ticket=self.client.reserve())
            self.next_renewal = time.monotonic() + 10
        nodes = self.app.call("tree")["nodes"]
        result = {}
        for key in ("phase", "state", "count", "last-tick", "starts", "reference"):
            labels = [item.get("label") for item in nodes if item.get("id") == "heartbeat." + key]
            if not labels:
                return None
            self.assertEqual(len(labels), 1, key)
            result[key] = labels[0]
        for key in ("count", "starts", "reference"):
            result[key] = int(result[key])
        return result

    def observe(self, description, predicate):
        # The deadline bounds a failed run. The app's independent reference
        # clock measures quiet intervals, even when the host is heavily loaded.
        deadline = time.monotonic() + 12
        while True:
            current = self.read()
            if current and predicate(current):
                return current
            if time.monotonic() >= deadline:
                self.fail(f"Expected {description}, last app observation {current}")
            time.sleep(0.1)

    def phase(self, phase, state, starts):
        return self.observe(f"{phase}, {state}, {starts} timer starts", lambda s:
                            (s["phase"], s["state"], s["starts"]) == (phase, state, starts))

    def next_tick(self, previous):
        current = self.observe("a new app tick", lambda s: s["count"] > previous["count"]
                               and s["last-tick"] != previous["last-tick"])
        self.assertEqual(current["phase"], "active")
        self.assertEqual(current["state"], "running")
        self.assertEqual(current["starts"], previous["starts"])
        stamp = datetime.fromisoformat(current["last-tick"].replace("Z", "+00:00"))
        self.assertIsNotNone(stamp.tzinfo)
        return current

    def frozen(self, baseline):
        def check(current):
            for key in ("phase", "state", "starts", "count", "last-tick"):
                self.assertEqual(current[key], baseline[key], key)
            return current["reference"] >= baseline["reference"] + 3

        self.observe("a steady heartbeat across three reference ticks", check)

    def transition(self, state):
        result = self.app.call("app_state", {"value": state}, self.client.reserve())
        self.assertIs(result["dispatched"], True)
        report = self.app.call("lifecycle")
        self.assertEqual(report["state"], state)
        self.assertIs(report["simulated"], True)
        self.assertIs(report["processSuspended"], False)

    def tap(self, name):
        self.assertIs(self.app.tap("heartbeat." + name)["dispatched"], True)

    def test_scene_phase_controls_pause_resume_stop_and_reset(self):
        args = dict(self.inspect("heartbeat"), offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.app = self.track(target).ready()
        self.next_renewal = time.monotonic() + 10
        self.assertIs(self.app.call("hello")["offline"], True)
        idle = self.phase("active", "idle", 0)
        self.assertEqual((idle["count"], idle["last-tick"]), (0, "none"))

        self.tap("start")
        running = self.phase("active", "running", 1)
        second = self.next_tick(self.next_tick(running))
        self.transition("background")
        self.assertEqual([n["id"] for n in self.app.call("tree")["nodes"]], ["appsim.home.app"])
        self.transition("background")
        # Read the independent clock and the app timer after leaving Home.
        time.sleep(3.2)

        self.transition("foreground")
        resumed = self.phase("active", "running", 2)
        self.assertGreaterEqual(resumed["reference"], second["reference"] + 3)
        self.assertEqual(resumed["count"], second["count"])
        self.assertEqual(resumed["last-tick"], second["last-tick"])
        self.transition("foreground")
        continued = self.next_tick(resumed)
        self.tap("stop")
        stopped = self.phase("active", "stopped", 2)
        self.assertGreaterEqual(stopped["count"], continued["count"])

        # A deliberate stop must survive another cycle without rearming.
        self.transition("background")
        self.assertEqual(self.app.call("geometry")["geometry"]["screen"], "home")
        self.transition("foreground")
        returned = self.phase("active", "stopped", 2)
        for key in ("count", "last-tick"):
            self.assertEqual(returned[key], stopped[key])
        self.frozen(returned)
        self.tap("reset")
        reset = self.phase("active", "idle", 0)
        self.assertEqual((reset["count"], reset["last-tick"]), (0, "none"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
