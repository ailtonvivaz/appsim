"""Exercise app-local LocalAuthentication callbacks through the public CLI."""
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, until


COMMANDS = ("biometrics", "biometric_enrollment", "biometric_response")


class Biometrics(EngineCase):
    def start(self, enabled=True, previous=None):
        args = dict(self.inspect("biometrics"), offline=True, history=True)
        if enabled:
            args["synthetic_biometrics"] = True
        if previous is None:
            target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        else:
            previous.disconnect()
            previous.manage("stop")
            self.client.wait(previous.target, lambda s: s["stage"] == "exited")
            until(previous.observer.gone)
            del args["name"]
            target = previous.manage("relaunch", args=args, ticket=self.client.reserve())
            self.runs.remove(previous)
        run = self.track(target).ready()
        if previous:
            self.assertEqual(run.target["instance"], previous.target["instance"])
            self.assertNotEqual(run.target["generation"], previous.target["generation"])
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello.get("synthetic_biometrics", False), enabled)
        for command in COMMANDS:
            self.assertEqual(hello["commands"].count(command), int(enabled))
        if enabled:
            self.assertEqual(hello["fidelity"]["biometrics"], "simulated")
            self.state(run, enrolled=False)
        else:
            self.assertNotIn("biometrics", hello["fidelity"])
        self.labels(run, "Ready" if enabled else "Disabled", 0)
        return run

    def labels(self, run, result, callbacks, sensor=None):
        # Wait for the app to apply the callback on its own main queue.
        expected = {"bio-result": result, "bio-callbacks": str(callbacks)}
        if sensor:
            expected["bio-sensor"] = sensor
        actual = {}

        def matches():
            actual.clear()
            actual.update({item["id"]: item.get("label") for item in run.call("tree")["nodes"]
                           if item.get("id") in expected})
            return actual == expected

        try:
            until(matches)
        except AssertionError:
            self.assertEqual(actual, expected)
            raise

    def state(self, run, sensor="face_id", enrolled=True, failures=0, active=False):
        state = run.call("biometrics")
        sequence = state.pop("sequence")
        prompt = state.pop("prompt")
        self.assertIs(type(sequence), int)
        self.assertGreater(sequence, 0)
        self.assertIs(type(prompt), int)
        self.assertLess(prompt, 1 << 53)
        if active:
            self.assertGreater(prompt, 0)
        else:
            self.assertEqual(prompt, 0)
        self.assertIs(state.get("enrolled"), enrolled)
        self.assertIs(state.get("locked_out"), failures == 5)
        self.assertIs(type(state.get("failures")), int)
        self.assertEqual(state, dict(sensor=sensor, enrolled=enrolled,
                                     failures=failures, locked_out=failures == 5))
        return prompt

    def enroll(self, run, sensor="face_id", enrolled=True):
        args = dict(sensor=sensor, enrolled=enrolled)
        receipt = run.call("biometric_enrollment", args, run.client.reserve())
        self.assertIs(receipt["dispatched"], True)
        self.state(run, sensor=sensor, enrolled=enrolled)

    def begin(self, run, sensor="face_id", failures=0, button="begin"):
        self.assertIs(run.tap(button)["dispatched"], True)
        until(lambda: run.call("biometrics")["prompt"] > 0)
        return self.state(run, sensor=sensor, failures=failures, active=True)

    def respond(self, run, prompt, outcome):
        ticket = run.client.reserve()
        args = dict(prompt=prompt, outcome=outcome)
        receipt = run.call("biometric_response", args, ticket)
        self.assertIs(receipt["dispatched"], True)
        self.assertEqual(set(receipt), {"dispatched", "sequence"})
        return ticket

    def test_explicit_opt_in_and_guarded_fixture(self):
        for offline, value in [(False, "yes"), (True, None), (True, 1), (True, "true")]:
            args = dict(self.inspect("biometrics"), offline=offline, synthetic_biometrics=value)
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=args, ticket=self.client.reserve())
        original = self.start()
        self.enroll(original, "touch_id")
        old = self.begin(original, "touch_id")
        fresh = self.start(previous=original)
        with self.assertRaisesRegex(EngineError, "^stale_target$"):
            self.respond(fresh, old, "match")
        self.labels(fresh, "Ready", 0)
        disabled = self.start(enabled=False, previous=fresh)
        for command, args in [
            ("biometrics", {}),
            ("biometric_enrollment", dict(sensor="face_id", enrolled=True)),
            ("biometric_response", dict(prompt=1, outcome="match")),
        ]:
            with self.assertRaisesRegex(EngineError, "^unsupported$"):
                disabled.call(command, args, self.client.reserve() if args else "")

    def test_sensors_authorization_and_exactly_once_replies(self):
        run = self.start()
        grant = run.manage("grant", args={"role": "observer"})
        viewer = Run(Client(CLI, grant["auth"]), run.target, self.root)
        self.addCleanup(viewer.disconnect)
        grant = run.manage("grant", args={"role": "driver"})
        driver = Run(Client(CLI, grant["auth"]), run.target, self.root)
        self.addCleanup(driver.disconnect)
        with self.assertRaisesRegex(EngineError, "^denied$"):
            viewer.call("biometrics")
        with self.assertRaisesRegex(EngineError, "^denied$"):
            self.enroll(viewer)
        read_ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("biometrics", ticket=read_ticket)
        self.assertEqual(self.client.manage("operation", ticket=read_ticket)["state"], "reserved")
        self.client.manage("cancel", ticket=read_ticket)
        for command, args in [
            ("biometrics", dict(prompt=1)),
            ("biometric_enrollment", dict(sensor="none", enrolled=True)),
            ("biometric_enrollment", dict(sensor="touch_id", enrolled=1)),
            ("biometric_response", dict(prompt=True, outcome="match")),
            ("biometric_response", dict(prompt=1 << 53, outcome="match")),
            ("biometric_response", dict(prompt=1, outcome="other")),
            ("biometric_response", dict(prompt=1, outcome="match", extra=True)),
        ]:
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call(command, args, "" if command == "biometrics" else self.client.reserve())
        run.tap("probe")
        self.labels(run, "Not enrolled", 0, "Face ID")
        run.tap("begin")
        self.labels(run, "Not enrolled", 1)
        self.enroll(run, "none", False)
        run.tap("begin")
        self.labels(run, "Unavailable", 2, "None")
        self.enroll(driver, "touch_id")
        run.tap("probe")
        self.labels(run, "Available", 2, "Touch ID")
        run.tap("noninteractive")
        self.labels(run, "Not interactive", 3)
        prompt = self.begin(run, "touch_id", button="owner")
        self.labels(run, "Pending", 3, "Touch ID")
        self.assertEqual(self.state(driver, "touch_id", active=True), prompt)
        with self.assertRaisesRegex(EngineError, "^denied$"):
            self.respond(viewer, prompt, "match")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.enroll(run)
        ticket = self.respond(run, prompt, "match")
        self.labels(run, "Matched", 4)
        args = dict(prompt=prompt, outcome="match")
        self.assertEqual(run.call("biometric_response", args, ticket)["state"], "complete")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            run.call("biometric_response", dict(args, outcome="cancel"), ticket)
        with self.assertRaisesRegex(EngineError, "^stale_target$"):
            self.respond(run, prompt, "match")
        self.state(driver, "touch_id")
        self.labels(run, "Matched", 4)

    def test_failed_attempts_cancel_and_lockout(self):
        run = self.start()
        self.enroll(run)
        for attempt in range(1, 5):
            prompt = self.begin(run, failures=attempt-1)
            self.respond(run, prompt, "non-match")
            self.labels(run, "Non-match", attempt, "Face ID")
            self.state(run, failures=attempt)
        self.respond(run, self.begin(run, failures=4), "cancel")
        self.labels(run, "User cancel", 5)
        self.respond(run, self.begin(run, failures=4), "non-match")
        self.labels(run, "Lockout", 6)
        self.state(run, failures=5)
        run.tap("begin")
        self.labels(run, "Lockout", 7)
        self.enroll(run)
        self.respond(run, self.begin(run), "non-match")
        self.labels(run, "Non-match", 8)
        self.respond(run, self.begin(run, failures=1), "match")
        self.labels(run, "Matched", 9)
        self.state(run)
        self.respond(run, self.begin(run), "lockout")
        self.labels(run, "Lockout", 10)
        self.state(run, failures=5)
        self.enroll(run, enrolled=False)
        run.tap("probe")
        self.labels(run, "Not enrolled", 10)

    def test_context_invalidation_release_overlap_and_instance_isolation(self):
        run, sibling = self.start(), self.start()
        self.enroll(run)
        first = self.begin(run)
        self.state(sibling, enrolled=False)
        run.tap("overlap")
        self.labels(run, "System cancel", 1)
        self.assertEqual(self.state(run, active=True), first)
        run.tap("invalidate")
        self.labels(run, "App cancel", 2)
        self.state(run)
        run.tap("invalidate")
        run.tap("retry")
        self.labels(run, "Invalid context", 3)
        second = self.begin(run)
        self.assertNotEqual(first, second)
        with self.assertRaisesRegex(EngineError, "^stale_target$"):
            self.respond(run, first, "match")
        self.assertEqual(self.state(run, active=True), second)
        run.tap("release")
        self.labels(run, "App cancel", 4)
        self.state(run)
        with self.assertRaisesRegex(EngineError, "^stale_target$"):
            self.respond(run, second, "match")
        self.enroll(sibling, "touch_id")
        third = self.begin(sibling, "touch_id")
        self.respond(sibling, third, "cancel")
        self.labels(sibling, "User cancel", 1, "Touch ID")
        self.labels(run, "App cancel", 4, "Face ID")


if __name__ == "__main__":
    unittest.main(verbosity=2)
