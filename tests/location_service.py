"""Control simulated location availability independently of app authorization."""

import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


class LocationService(EngineCase):
    def start(self, fixture="location"):
        args = dict(self.inspect(fixture), offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello["supports_location_services"], True)
        return run

    def change(self, run, command="location", **args):
        ticket = self.client.reserve()
        self.assertIs(run.call(command, args, ticket)["dispatched"], True)
        return ticket

    def press(self, run, button):
        before = node(run.call("tree"), "action")["label"]
        count = 1 if before == "Ready" else int(before.split()[-1]) + 1
        self.assertTrue(run.tap(button)["dispatched"])
        until(lambda: node(run.call("tree"), "action")["label"] == f"{button} {count}")

    def report(self, run, enabled, saved):
        report = run.call("permissions")
        self.assertIs(report["locationServicesEnabled"], enabled)
        self.assertEqual(report["states"]["location"], saved)
        self.assertEqual(report["waiting"], [])

    def read(self, run, enabled, saved, cached=False):
        self.report(run, enabled, saved)
        # The fixture reads the three Core Location getters itself. Both a
        # disabled service and a denied app yield effective status 2.
        effective = {"undetermined": 0, "denied": 2, "always": 3}.get(saved, 4) if enabled else 2
        expected = f"{'on' if enabled else 'off'} {effective} {'fix' if cached else 'empty'}"
        self.press(run, "read")
        self.assertEqual(node(run.call("tree"), "service")["label"], expected)

    def events(self, run, *expected):
        self.assertTrue(run.call("settle", {"quiet_ms": 200})["stable"])
        self.assertEqual(node(run.call("tree"), "events")["label"], " | ".join(expected) or "None")

    def test_watch_resumes_only_with_a_fresh_fix(self):
        run = self.start()
        self.change(run, "permission", name="location", value="granted")
        self.change(run, lat=10, lon=20)
        self.press(run, "watch")
        self.read(run, True, "granted", cached=True)
        self.events(run, "10.00 20.00")
        ticket = self.change(run, enabled=False)
        self.assertEqual(run.call("location", {"enabled": False}, ticket)["state"], "complete")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            run.call("location", {"enabled": True}, ticket)
        self.change(run, enabled=False)
        self.read(run, False, "granted")
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.change(run, lat=11, lon=21)
        self.events(run, "10.00 20.00", "Denied")
        self.change(run, enabled=True)
        self.read(run, True, "granted")
        self.events(run, "10.00 20.00", "Denied")
        self.change(run, lat=12, lon=22)
        self.change(run, enabled=True)
        self.read(run, True, "granted", cached=True)
        self.events(run, "10.00 20.00", "Denied", "12.00 22.00")
        self.change(run, enabled=False)
        self.press(run, "stop")
        self.change(run, enabled=True)
        self.change(run, lat=13, lon=23)
        self.events(run, "10.00 20.00", "Denied", "12.00 22.00", "Denied")

    def test_pending_and_new_requests_fail_once_and_need_a_new_request(self):
        run = self.start()
        self.change(run, "permission", name="location", value="always")
        self.press(run, "request")
        self.events(run)
        self.change(run, enabled=False)
        self.read(run, False, "always")
        self.events(run, "Denied")
        self.press(run, "request")
        self.events(run, "Denied", "Denied")
        self.change(run, enabled=True)
        self.read(run, True, "always")
        self.change(run, lat=-2, lon=3)
        self.events(run, "Denied", "Denied")
        self.press(run, "request")
        self.events(run, "Denied", "Denied", "-2.00 3.00")

    def test_service_is_local_and_temporary_while_permission_persists(self):
        run = self.start()
        sibling = self.start()
        self.change(run, "permission", name="location", value="denied")
        self.read(run, True, "denied")
        self.change(run, enabled=False)
        self.change(run, "permission", name="location", value="granted_approximate")
        self.read(run, False, "granted_approximate")
        self.read(sibling, True, "undetermined")
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        source = self.inspect("location")
        source.pop("name")
        target = run.manage("relaunch", args=source, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.assertIs(fresh.call("hello")["offline"], True)
        self.read(fresh, True, "granted_approximate")
        self.read(sibling, True, "undetermined")

    def test_disabled_request_never_queues_a_sheet_or_consumes_a_policy(self):
        run = self.start("permission-return")
        self.change(run, enabled=False)
        until(lambda: node(run.call("tree"), "callback")["label"] == "Denied")
        self.assertTrue(run.tap("request")["dispatched"])
        self.assertTrue(run.call("settle", {"quiet_ms": 250})["stable"])
        self.report(run, False, "undetermined")
        self.change(run, "permission", name="*", value="granted")
        self.assertTrue(run.tap("request")["dispatched"])
        self.assertTrue(run.call("settle", {"quiet_ms": 250})["stable"])
        self.report(run, False, "undetermined")
        self.assertEqual(run.call("permissions")["next"], "granted")
        self.change(run, "permission", name="*", value="undetermined")
        self.change(run, enabled=True)
        self.report(run, True, "undetermined")
        until(lambda: node(run.call("tree"), "callback")["label"] == "Undetermined")
        self.assertTrue(run.tap("request")["dispatched"])
        until(lambda: run.call("permissions")["waiting"] == ["location"])
        # A switch cannot answer a pending permission on the user's behalf.
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.change(run, enabled=False)
        report = run.call("permissions")
        self.assertEqual(report["waiting"], ["location"])
        self.assertIs(report["locationServicesEnabled"], True)
        self.change(run, "permission", name="location", value="denied")
        self.report(run, True, "denied")

    def test_switch_requires_driver_ticket_and_exact_shape(self):
        run = self.start()
        for args in ({}, {"enabled": None}, {"enabled": 0}, {"enabled": 1}, {"enabled": "false"},
                     {"enabled": False, "lat": 0}, {"enabled": False, "lat": 0, "lon": 0},
                     {"enabled": False, "other": 0}, {"lat": True, "lon": 1}, {"lat": 0}):
            with self.subTest(args=args), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("location", args, self.client.reserve())
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("location", {"enabled": False})
        viewer = Client(CLI, run.manage("grant", args={"role": "observer"})["auth"])
        observer = Run(viewer, run.target, self.root)
        try:
            self.report(observer, True, "undetermined")
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("location", {"enabled": False}, viewer.reserve())
            self.read(run, True, "undetermined")
        finally:
            observer.disconnect()


if __name__ == "__main__":
    unittest.main(verbosity=2)
