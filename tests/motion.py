"""Drive a guarded Core Motion and UIKit client through control v2."""
import json
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


COMMANDS = ("motion", "set_motion", "shake")
ACCELERATION = [0.25, -0.5, 1]
ROTATION = [-2, 0, 1.5]
PAIR = dict(acceleration=ACCELERATION, rotation_rate=ROTATION)


class Motion(EngineCase):
    def start(self):
        args = dict(self.inspect("motion"), offline=True, synthetic_motion=True,
                    history=True, language="en-US", profile="iphone-15-pro")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        self.negotiated(run)
        self.report(run, permission="undetermined")
        self.app(run, accelerations=0, rotations=0, began=0, ended=0)
        return run

    def negotiated(self, run):
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello["synthetic_motion"], True)
        self.assertEqual(hello["fidelity"]["motion"], "simulated")
        for name in COMMANDS:
            self.assertEqual(hello["commands"].count(name), 1)

    def app(self, run, **expected):
        def observed():
            tree = run.call("tree")
            self.assertEqual(node(tree, "status")["label"], "Ready")
            values = json.loads(node(tree, "metrics")["value"])
            self.assertEqual(values["errors"], 0, values)
            return all(values[key] == value for key, value in expected.items())
        until(observed)

    def report(self, run, permission="granted", active=False, acceleration=None,
               rotation_rate=None, shakes=0):
        result = run.call("motion")
        seq = result.pop("sequence")
        self.assertIs(type(seq), int)
        self.assertGreater(seq, 0)
        self.assertEqual(result, dict(permission=permission, acceleration=acceleration,
                                     rotation_rate=rotation_rate, shakes=shakes,
                                     accelerometer_active=active, gyro_active=active))
        return seq

    def send(self, run, cmd, args=None):
        ticket = run.client.reserve()
        receipt = run.call(cmd, args or {}, ticket)
        self.assertEqual(set(receipt), {"sequence", "dispatched"})
        self.assertIs(receipt["dispatched"], True)
        self.assertGreater(receipt["sequence"], 0)
        return ticket

    def reject(self, run, cmd, args, code, reserved=False):
        ticket = run.client.reserve()
        with self.assertRaisesRegex(EngineError, f"^{code}$"):
            run.call(cmd, args, ticket)
        receipt = run.client.manage("operation", ticket=ticket)
        if reserved:
            self.assertEqual(receipt["state"], "reserved")
            run.client.manage("cancel", ticket=ticket)
        else:
            self.assertEqual(receipt["state"], "rejected")
            self.assertEqual(receipt["result"], {"error": code})

    def press(self, run, key):
        def available():
            item = next((n for n in run.call("tree")["nodes"] if n.get("id") == key), None)
            return item and not any(item.get(flag) for flag in ("disabled", "offscreen", "covered"))
        until(available)
        self.assertIs(run.tap(key)["dispatched"], True)

    def grant(self, run, value="granted", key="motion"):
        self.send(run, "permission", dict(name=key, value=value))
        until(lambda: not run.call("permissions")["waiting"])
        self.assertEqual(run.call("permissions")["states"]["motion"], value)

    def test_app_callbacks_polling_partial_updates_and_permission_sheet(self):
        run = self.start()
        self.reject(run, "set_motion", PAIR, "conflict")
        self.press(run, "listen")
        until(lambda: run.call("permissions")["waiting"] == ["motion"])
        self.grant(run)
        self.press(run, "poll")
        self.app(run, listening=True, polling=True, poll_a=None, poll_r=None)
        self.report(run, active=True)
        ticket = self.send(run, "set_motion", PAIR)
        self.app(run, accelerations=1, rotations=1, acceleration=ACCELERATION, rotation=ROTATION,
                 poll_a=ACCELERATION, poll_r=ROTATION, same_time=True)
        self.report(run, active=True, **PAIR)
        self.assertEqual(run.call("set_motion", PAIR, ticket)["state"], "complete")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            run.call("set_motion", dict(acceleration=ACCELERATION), ticket)
        second = [-16, 0, 16]
        self.send(run, "set_motion", dict(acceleration=second))
        self.app(run, accelerations=2, rotations=1, poll_a=second, poll_r=ROTATION, same_time=False)
        self.report(run, active=True, acceleration=second, rotation_rate=ROTATION)
        self.send(run, "set_motion", dict(rotation_rate=[100, 0, -100]))
        self.app(run, accelerations=2, rotations=2, rotation=[100, 0, -100], poll_a=second)
        self.press(run, "stop")
        self.send(run, "set_motion", PAIR)
        self.press(run, "read")
        self.app(run, accelerations=2, rotations=2, listening=False, polling=False, poll_a=None, poll_r=None)
        self.report(run, **PAIR)

    def test_revocation_reset_and_deallocation_drop_queued_values(self):
        run = self.start()
        self.grant(run)
        self.press(run, "listen")
        self.press(run, "suspend")
        self.app(run, suspended=True)
        self.send(run, "set_motion", PAIR)
        self.grant(run, "denied")
        self.report(run, permission="denied")
        self.reject(run, "set_motion", PAIR, "conflict")
        self.press(run, "read")
        self.app(run, listening=False, accelerations=0, rotations=0)
        self.grant(run)
        self.report(run, active=True)
        self.press(run, "resume")
        self.app(run, drained=1, accelerations=0, rotations=0)
        self.press(run, "suspend")
        for x in range(5):
            self.send(run, "set_motion", dict(acceleration=[x, 0, 0]))
        self.press(run, "resume")
        self.app(run, drained=2, accelerations=1, rotations=0, acceleration=[4, 0, 0])
        self.press(run, "suspend")
        self.send(run, "set_motion", PAIR)
        self.press(run, "release")
        self.press(run, "resume")
        self.app(run, drained=3, listening=False, accelerations=1, rotations=0)
        self.report(run, **PAIR)
        self.grant(run, "undetermined", key="*")
        self.report(run, permission="undetermined")

    def test_shake_replay_and_observer_cannot_drive_or_read_samples(self):
        run = self.start()
        self.grant(run, "denied")
        self.press(run, "read")
        self.app(run, focused=True)
        ticket = self.send(run, "shake")
        self.app(run, began=1, ended=1, accelerations=0, rotations=0)
        run.disconnect()
        self.assertEqual(run.call("shake", {}, ticket)["state"], "complete")
        self.report(run, permission="denied", shakes=1)
        observer = Run(Client(CLI, run.manage("grant", args={"role": "observer"})["auth"]),
                       run.target, self.root)
        try:
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("motion")
            self.reject(observer, "set_motion", PAIR, "denied", reserved=True)
            self.reject(observer, "shake", {}, "denied", reserved=True)
        finally:
            observer.disconnect()
        self.app(run, began=1, ended=1, accelerations=0, rotations=0)

    def test_exact_arguments_and_vector_limits(self):
        run = self.start()
        self.grant(run)
        self.reject(run, "motion", {}, "invalid_request", reserved=True)
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("motion", {"extra": True})
        for cmd, args in (("set_motion", PAIR), ("shake", {})):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call(cmd, args)
        for args in ({}, {"acceleration": None}, {"acceleration": [0, 0]},
                     {"rotation_rate": [1, 2, 3, 4]}, {"acceleration": [0, True, 0]},
                     {"rotation_rate": ["0", 0, 0]}, {"acceleration": [0, -16.01, 0]},
                     dict(PAIR, rotation_rate=[101, 0, 0]), dict(PAIR, timestamp=10)):
            self.reject(run, "set_motion", args, "invalid_request", reserved=True)
        self.reject(run, "shake", {"count": 1}, "invalid_request", reserved=True)
        self.report(run)

    def test_offline_opt_in_and_generation_isolation(self):
        args = self.inspect("motion")
        for fields in (dict(offline=False, synthetic_motion=None), dict(offline=True, synthetic_motion=1), dict(offline=True, synthetic_motion="true")):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(args, **fields), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        target = self.client.manage("launch", args=dict(args, offline=True), ticket=self.client.reserve())
        inert = self.track(target).ready()
        hello = inert.call("hello")
        self.assertFalse(hello.get("synthetic_motion", False))
        self.assertNotIn("motion", hello["fidelity"])
        for cmd in COMMANDS:
            self.assertNotIn(cmd, hello["commands"])
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            inert.call("motion")
        self.assertEqual(node(inert.call("tree"), "status")["label"], "Unavailable")
        run = self.start()
        self.grant(run)
        self.send(run, "set_motion", PAIR)
        self.report(run, **PAIR)
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        args = dict(self.inspect("motion"), offline=True, synthetic_motion=True)
        del args["name"]
        target = run.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.negotiated(fresh)
        self.report(fresh)


if __name__ == "__main__":
    unittest.main()
