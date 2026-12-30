"""Read a virtual BLE battery from a guarded, app-side Core Bluetooth client."""
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


class Bluetooth(EngineCase):
    def start(self):
        args = dict(self.inspect("bluetooth"), offline=True, synthetic_bluetooth=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello["synthetic_bluetooth"], True)
        self.assertEqual(hello["fidelity"]["bluetooth"], "simulated")
        for name in ("bluetooth", "set_bluetooth"):
            self.assertEqual(hello["commands"].count(name), 1)
        self.labels(run, power="On", status="Idle", scan="Stopped", events="1 0 0")
        self.snapshot(run)
        return run

    def labels(self, run, **expected):
        actual = {}

        def matches():
            tree = run.call("tree")
            actual.clear()
            actual.update({item.get("id"): item.get("label") for item in tree["nodes"]
                           if item.get("id") in ("power", "status", "scan", "events", "value")})
            return all(actual.get(key) == value for key, value in expected.items())
        try:
            until(matches)
        except AssertionError:
            self.fail(f"Expected {expected}, app reported {actual}")

    def snapshot(self, run, **changes):
        expected = dict(state="powered_on", battery=75, scanning=False, connected=False,
                        discoveries=0, reads=0)
        expected.update(changes)
        reply = run.call("bluetooth")
        sequence = reply.pop("sequence")
        self.assertIs(type(sequence), int)
        self.assertGreater(sequence, 0)
        self.assertEqual(reply, expected)
        for field, value in expected.items():
            self.assertIs(type(reply[field]), type(value))
        return sequence

    def press(self, run, action, **expected):
        self.assertIs(run.tap(action)["dispatched"], True)
        self.labels(run, **expected)

    def change(self, run, **fields):
        ticket = self.client.reserve()
        result = run.call("set_bluetooth", fields, ticket)
        self.assertEqual(set(result), {"dispatched", "sequence"})
        self.assertIs(result["dispatched"], True)
        self.assertGreater(result["sequence"], 0)
        return ticket

    def test_matching_scan_connect_discover_read_and_disconnect(self):
        run = self.start()
        self.press(run, "filtered", scan="Scanning", status="Searching")
        self.assertTrue(run.call("settle", {"quiet_ms": 120})["stable"])
        self.snapshot(run, scanning=True)
        self.press(run, "cancel", scan="Stopped", status="Not scanning")
        self.snapshot(run)
        self.press(run, "search", status="Discovered", scan="Scanning", events="1 1 0")
        self.press(run, "stop", scan="Stopped")
        self.press(run, "interrupt", status="Disconnected", events="1 1 0")
        self.snapshot(run, discoveries=1)
        self.press(run, "connect", status="Read", value="75%", events="1 1 1")
        self.snapshot(run, discoveries=1, reads=1, connected=True)
        ticket = self.change(run, battery=0)
        self.assertEqual(run.call("set_bluetooth", {"battery": 0}, ticket)["state"], "complete")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            run.call("set_bluetooth", {"battery": 10}, ticket)
        # This characteristic has no notifications. A new read is required.
        self.labels(run, value="75%", events="1 1 1")
        self.press(run, "read", value="0%", events="1 1 2")
        self.press(run, "write", status="Read only", value="0%")
        self.snapshot(run, battery=0, discoveries=1, reads=2, connected=True)
        self.press(run, "disconnect", status="Disconnected")
        self.press(run, "read", status="Not connected")
        self.snapshot(run, battery=0, discoveries=1, reads=2)
        self.assertEqual(run.call("permissions")["waiting"], [])

    def test_power_loss_invalidates_link_and_does_not_resume_a_scan(self):
        run = self.start()
        self.press(run, "any", status="Discovered", scan="Scanning")
        self.press(run, "connect", status="Read", value="75%", events="1 1 1")
        self.snapshot(run, scanning=True, connected=True, discoveries=1, reads=1)
        self.change(run, state="powered_off", battery=100)
        self.labels(run, power="Off", scan="Stopped", status="Link lost", events="2 1 1")
        self.press(run, "search", status="Not scanning", scan="Stopped")
        self.press(run, "connect", status="Connection failed")
        self.press(run, "read", status="Not connected")
        self.change(run, state="powered_off")
        self.snapshot(run, state="powered_off", battery=100, discoveries=1, reads=1)
        self.change(run, state="powered_on")
        self.labels(run, power="On", scan="Stopped", events="3 1 1")
        self.snapshot(run, battery=100, discoveries=1, reads=1)
        self.press(run, "search", status="Discovered", events="3 2 1")
        self.press(run, "connect", status="Read", value="100%", events="3 2 2")
        self.press(run, "stale", status="Stale handle", value="100%", events="3 2 2")
        self.press(run, "queue", status="Queue matched", scan="Scanning", events="3 2 2")
        self.snapshot(run, battery=100, discoveries=3, reads=2, scanning=True, connected=True)
        self.assertEqual(run.call("permissions")["waiting"], [])

    def test_bounded_commands_isolation_and_observer_access(self):
        run = self.start()
        sibling = self.start()
        for bad in ({}, {"state": "on"}, {"state": None}, {"battery": True}, {"battery": 1.0},
                    {"battery": -1}, {"battery": 101}, {"battery": None}, {"battery": "1"},
                    {"state": "powered_off", "scan": False}, {"battery": 12, "peer": "other"}):
            with self.subTest(bad=bad), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("set_bluetooth", bad, self.client.reserve())
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("set_bluetooth", {"battery": 1})
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("bluetooth", {"battery": 1})
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("bluetooth", ticket=self.client.reserve())
        observer = Run(Client(CLI, run.manage("grant", args={"role": "observer"})["auth"]),
                       run.target, self.root)
        try:
            before = self.snapshot(run)
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("bluetooth")
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("set_bluetooth", {"battery": 9}, observer.client.reserve())
            self.change(run, state="powered_off", battery=42)
            self.labels(run, power="Off", events="2 0 0")
            self.assertGreater(self.snapshot(run, state="powered_off", battery=42), before)
            self.snapshot(sibling)
            self.labels(sibling, power="On", events="1 0 0")
        finally:
            observer.disconnect()

    def test_launch_requires_explicit_opt_in_and_fixture_stays_inert(self):
        source = self.inspect("bluetooth")
        for fields in (dict(offline=False, synthetic_bluetooth=None), dict(offline=True, synthetic_bluetooth="true"), dict(offline=True, synthetic_bluetooth=1)):
            ticket = self.client.reserve()
            with self.subTest(fields=fields), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(source, **fields), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        target = self.client.manage("launch", args=dict(source, offline=True), ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertFalse(hello.get("synthetic_bluetooth", False))
        self.assertNotIn("bluetooth", hello["fidelity"])
        self.assertNotIn("bluetooth", hello["commands"])
        self.assertNotIn("set_bluetooth", hello["commands"])
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("bluetooth")
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("set_bluetooth", {"battery": 30}, self.client.reserve())
        tree = run.call("tree")
        self.assertEqual(node(tree, "power")["label"], "Unavailable")
        self.assertNotIn("search", [item.get("id") for item in tree["nodes"]])
        self.assertEqual(run.call("permissions")["waiting"], [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
