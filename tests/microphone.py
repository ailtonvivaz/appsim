"""Offline synthetic microphone checks through a guarded AVFoundation client."""
import json
import wave
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until
from counter import pixel


class Microphone(EngineCase):
    def start(self):
        args = dict(self.inspect("microphone"), offline=True, synthetic_microphone=True,
                    language="en-US", history=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        self.negotiated(run)
        self.labels(run, authorization="Pending", status="Idle")
        self.state(run, False, 0)
        self.metrics(run, requests=0, recordings=0, published=False, saved=0)
        return run

    def negotiated(self, run):
        # Never press a fixture control before confirming both feature flags.
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello["synthetic_microphone"], True)
        self.assertEqual(hello["commands"].count("microphone"), 1)
        self.assertEqual(hello["fidelity"]["microphone"], "simulated")

    def labels(self, run, **expected):
        def matches():
            labels = {item.get("id"): item.get("label") for item in run.call("tree")["nodes"]}
            self.assertNotEqual(labels.get("status"), "Unavailable", "fixture guard refused the adapter")
            return all(labels.get(key) == value for key, value in expected.items())
        until(matches)

    def press(self, run, key):
        def ready():
            target = next((item for item in run.call("tree")["nodes"] if item.get("id") == key), None)
            return target and not any(target.get(flag) for flag in ("disabled", "offscreen", "covered"))
        until(ready)
        self.assertIs(run.tap(key)["dispatched"], True)

    def state(self, run, recording, completed):
        result = run.call("microphone")
        self.assertEqual(set(result), {"sequence", "recording", "completed", "source", "repeat"})
        self.assertIs(result["recording"], recording)
        self.assertIs(type(result["completed"]), int)
        self.assertEqual(result["completed"], completed)
        self.assertIs(type(result["sequence"]), int)
        self.assertGreater(result["sequence"], 0)
        return result["sequence"]

    def metrics(self, run, **expected):
        data = json.loads(node(run.call("tree"), "metrics")["value"])
        for key, value in expected.items():
            self.assertEqual(data[key], value, key)
        return data

    def meter(self, run, active):
        tree = run.call("tree")
        x, y, _, h = node(tree, "meter")["frame"]
        shot = run.call("shot", {"scale": 1})
        self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
        actual = pixel(shot["data"], x + 12, y + h // 2)
        expected = (20, 175, 125) if active else (31, 48, 79)
        self.assertLessEqual(max(abs(a - b) for a, b in zip(actual, expected)), 12, actual)

    def permission(self, run, value):
        args = dict(name="microphone", value=value)
        self.assertIs(run.call("permission", args, self.client.reserve())["dispatched"], True)
        self.assertEqual(run.call("permissions")["states"]["microphone"], value)

    def answer(self, run, grant):
        self.press(run, "request")
        until(lambda: run.call("permissions")["waiting"] == ["microphone"])
        suffix = "allow" if grant else "deny"
        self.press(run, "kTCCServiceMicrophone-" + suffix + "-button")
        until(lambda: not run.call("permissions")["waiting"])
        expected = "granted" if grant else "denied"
        self.assertEqual(run.call("permissions")["states"]["microphone"], expected)
        self.labels(run, authorization=expected.title(), status="Idle")
        self.metrics(run, requests=1)

    def record(self, run, completed):
        self.press(run, "start")
        self.labels(run, status="Recording")
        self.state(run, True, completed)

        def moving():
            data = self.metrics(run, published=False, saved=completed)
            return data["time_ms"] >= 180 and data["changes"] and -55 < data["power"] <= data["peak"] <= 0

        until(moving)
        return self.metrics(run, published=False, valid=False, saved=completed)

    def stop(self, run, saved, elapsed):
        self.press(run, "stop")
        self.labels(run, status="Saved")
        self.state(run, False, saved)
        data = self.metrics(run, saved=saved, published=True, valid=True, repeated=saved > 1)
        self.assertGreaterEqual(data["frames"], 2400)
        self.assertLessEqual(data["frames"], 60 * 48000)
        self.assertAlmostEqual(data["duration_ms"], data["frames"] / 48, delta=1)
        self.assertGreaterEqual(data["duration_ms"] + 1, elapsed)

    def test_permission_meter_and_two_deterministic_waves(self):
        run = self.start()
        self.meter(run, False)
        self.answer(run, True)
        first = self.record(run, 0)
        self.assertGreater(first["samples"], 1)
        self.meter(run, True)
        self.stop(run, 1, first["time_ms"])
        self.meter(run, False)
        second = self.record(run, 1)
        self.stop(run, 2, second["time_ms"])
        self.metrics(run, requests=1, recordings=2)
        # File contents and temporary URLs belong to the app, not its control state.
        for response in (run.manage("history"), run.manage("status"), run.call("microphone")):
            self.assertFalse(".wav" in json.dumps(response), "application file path leaked")

    def test_wav_repeat_meter_and_live_silence(self):
        run = self.start()
        self.assertIs(run.call("hello")["supports_microphone_wav"], True)
        path = self.root / "private-audio.wav"
        samples = b"\x00\x40\x00\xc0" * 1200
        with wave.open(str(path), "wb") as writer:
            writer.setparams((1, 2, 48000, 0, "NONE", "NONE"))
            writer.writeframes(samples)
        path.chmod(0o600)
        def select(source, **options):
            args = dict(source=source, **options)
            ticket = self.client.reserve()
            self.assertTrue(run.call("microphone_source", args, ticket)["dispatched"])
            self.assertEqual(run.call("microphone_source", args, ticket)["state"], "complete")
            self.assertEqual(run.call("microphone")["source"], source)
        select("wav", path=str(path), repeat=True)
        self.answer(run, True)
        self.press(run, "start")
        until(lambda: self.metrics(run)["time_ms"] >= 170)
        self.assertAlmostEqual(self.metrics(run)["power"], -6, delta=1)
        select("silence")
        until(lambda: self.metrics(run)["power"] <= -100)
        self.press(run, "stop")
        self.state(run, False, 1)
        folder = self.root / "instances" / run.target["instance"] / "home/tmp"
        with wave.open(str(next(folder.glob("*.wav"))), "rb") as reader:
            data = reader.readframes(reader.getnframes())
        self.assertTrue(data.startswith(samples * 3))
        self.assertTrue(data.endswith(bytes(2400)))
        select("off")
        select("tone")
        self.assertNotIn(path.name, json.dumps([run.manage("history"), run.call("microphone")]))

    def test_refusal_and_live_revocation_do_not_publish_or_resume_automatically(self):
        run = self.start()
        self.answer(run, False)
        self.press(run, "start")
        self.labels(run, status="Rejected")
        self.metrics(run, requests=1, recordings=0, published=False, saved=0)
        self.state(run, False, 0)
        self.permission(run, "granted")
        self.press(run, "request")
        self.labels(run, authorization="Granted", status="Idle")
        self.record(run, 0)
        self.permission(run, "denied")
        self.labels(run, status="Interrupted")
        self.state(run, False, 0)
        self.metrics(run, requests=2, recordings=1, saved=0, frames=0, published=False, valid=False)
        self.meter(run, False)
        self.press(run, "request")
        self.labels(run, authorization="Denied", status="Idle")
        self.permission(run, "granted")
        self.state(run, False, 0)
        self.press(run, "request")
        self.labels(run, authorization="Granted", status="Idle")
        self.metrics(run, published=False, requests=4)
        current = self.record(run, 0)
        self.stop(run, 1, current["time_ms"])

    def test_invalid_format_unsafe_destinations_and_existing_files_are_refused(self):
        run = self.start()
        self.answer(run, True)
        for key, status in (("invalid", "Invalid format rejected"), ("unsafe", "Unsafe paths rejected")):
            self.press(run, key)
            self.labels(run, status=status)
            self.metrics(run, recordings=0, published=False, saved=0, protected=key == "unsafe")
            self.state(run, False, 0)
        data = self.record(run, 0)
        self.stop(run, 1, data["time_ms"])

    def test_activity_is_local_to_each_live_instance_and_generation(self):
        run, sibling = self.start(), self.start()
        self.answer(run, True)
        live = self.record(run, 0)
        self.state(sibling, False, 0)
        self.assertEqual(sibling.call("permissions")["states"]["microphone"], "undetermined")
        self.answer(sibling, True)
        other = self.record(sibling, 0)
        self.stop(run, 1, live["time_ms"])
        self.state(sibling, True, 0)
        self.stop(sibling, 1, other["time_ms"])
        sibling.manage("renew", ticket=self.client.reserve())
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        args = self.inspect("microphone")
        del args["name"]
        target = run.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.negotiated(fresh)
        self.state(fresh, False, 0)
        self.metrics(fresh, requests=0, recordings=0, saved=0, published=False)
        self.state(sibling, False, 1)

    def test_read_is_ticketless_and_an_observer_cannot_grant_permission(self):
        run = self.start()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("microphone", {"recording": True})
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("microphone", ticket=ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.client.manage("cancel", ticket=ticket)
        observer = Run(Client(CLI, run.manage("grant", args={"role": "observer"})["auth"]),
                       run.target, self.root)
        try:
            self.state(observer, False, 0)
            ticket = observer.client.reserve()
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("permission", dict(name="microphone", value="granted"), ticket)
            observer.client.manage("cancel", ticket=ticket)
            self.answer(run, True)
            data = self.record(run, 0)
            sequence = self.state(observer, True, 0)
            self.stop(run, 1, data["time_ms"])
            self.assertGreater(self.state(observer, False, 1), sequence)
        finally:
            observer.disconnect()

    def test_explicit_opt_in_and_no_fallback_when_disabled(self):
        inert = self.inspect("normal")
        for fields in (dict(offline=False, synthetic_microphone=None), dict(offline=True, synthetic_microphone="true"), dict(offline=True, synthetic_microphone=1)):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(inert, **fields), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        args = dict(self.inspect("microphone"), offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertFalse(hello.get("synthetic_microphone", False))
        self.assertNotIn("microphone", hello["commands"])
        self.assertNotIn("microphone", hello["fidelity"])
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("microphone")
        tree = run.call("tree")
        self.assertEqual(node(tree, "status")["label"], "Unavailable")
        for key in ("request", "start", "stop", "invalid", "unsafe"):
            self.assertIs(node(tree, key)["disabled"], True)
        self.assertFalse(run.call("permissions")["waiting"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
