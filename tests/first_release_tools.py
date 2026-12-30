"""Exercise combined tools on one native sample, then a fresh generation."""
import json
import signal
import socket
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, until


FLAGS = (
    "synthetic_biometrics",
    "simulated_clock",
    "synthetic_motion",
    "synthetic_bluetooth",
    "synthetic_notifications",
    "sample_libraries",
    "diagnostics",
    "capture_network",
    "capture_audio",
    "inspect_data",
)
READS = (
    "biometrics",
    "regional_clock",
    "motion",
    "bluetooth",
    "user_notifications",
    "sample_libraries",
    "diagnostics",
    "diagnostic_logs",
    "network_flows",
    "audio_output",
    "audio_samples",
    "metro",
)
MUTATIONS = {
    "biometric_enrollment",
    "biometric_response",
    "set_regional_clock",
    "set_motion",
    "shake",
    "set_bluetooth",
    "deliver_notification",
    "respond_notification",
    "metro_reload",
}
LEVELS = {
    "biometrics": "simulated",
    "regional_clock": "foundation",
    "motion": "simulated",
    "bluetooth": "simulated",
    "user_notifications": "simulated",
    "sample_libraries": "partial",
    "diagnostics": "process_sample",
    "network_flows": "partial",
    "audio_output": "partial",
    "metro": "react_native_dev_server",
    "app_data": "read_only",
}


class FirstRelease(EngineCase):
    def open(self, fixture="normal", **options):
        args = dict(self.inspect(fixture), offline=True, **options)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        return self.track(target).ready()

    def delegated(self, run, role):
        auth = run.manage("grant", args={"role": role})["auth"]
        peer = Run(Client(CLI, auth), run.target, self.root)
        self.addCleanup(peer.disconnect)
        return peer

    def stop(self, run):
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)

    def test_tools_can_share_one_process_and_do_not_follow_the_home(self):
        with socket.socket() as local:
            local.bind(("127.0.0.1", 0))
            port = local.getsockname()[1]
            options = dict.fromkeys(FLAGS, True)
            options.update(metro_port=port, loopback_port=port, console_level="info",
                           capture_announcements=True, synthetic_camera=True,
                           synthetic_microphone=True)
            run = self.open(**options)
            hello = run.call("hello")
            current = run.manage("status")
            for key, value in options.items():
                self.assertEqual(hello[key], value)
                self.assertEqual(current[key], value)
            for key, value in LEVELS.items():
                self.assertEqual(hello["fidelity"][key], value)
                self.assertEqual(current["fidelity"][key], value)
            self.assertEqual(len(hello["commands"]), len(set(hello["commands"])))
            self.assertTrue(MUTATIONS <= set(hello["commands"]))
            observer = self.delegated(run, "observer")
            self.assertFalse(observer.call("hello")["can_drive"])
            driver = self.delegated(run, "driver")
            for command in READS:
                with self.subTest(command=command):
                    self.assertIn(command, hello["commands"])
                    with self.assertRaisesRegex(EngineError, "^denied$"):
                        observer.call(command)
                    reply = driver.call(command)
                    self.assertGreater(reply["sequence"], 0)
                    self.assertNotIn("geometry", reply)
            self.assertEqual(run.call("metro")["state"], "unavailable")
            for peer in [driver, observer]:
                for command in ["diagnostic_report", "data_sources"]:
                    with self.assertRaisesRegex(EngineError, "^denied$"):
                        peer.manage(command)
                peer.disconnect()
            self.assertIsInstance(run.manage("data_sources")["sources"], list)
            self.assertEqual(run.manage("diagnostic_report")["assessment"], "pending")
            self.stop(run)
            report = run.manage("diagnostic_report")
            self.assertEqual(report["assessment"], "requested")
            self.assertEqual(report["cleanup"], "complete")
            self.assertIsNotNone(report["confirmed_ms"])
            clone = run.manage("clone", args={"include_data": True, "name": "independent"},
                               ticket=self.client.reserve())
            copy = self.track(clone)
            for key in FLAGS + ("metro_port",):
                self.assertNotIn(key, copy.manage("status"))
            with self.assertRaisesRegex(EngineError, "^unsupported$"):
                copy.manage("data_sources")
            args = self.inspect()
            del args["name"]
            # Even an inherited offline profile and a retained home cannot
            # silently re-enable a previously selected tool.
            target = run.manage("relaunch", args=args, ticket=self.client.reserve())
            self.runs.remove(run)
            fresh = self.track(target).ready()
            disabled = fresh.call("hello")
            self.assertIs(disabled["offline"], True)
            self.assertFalse(set(READS).intersection(disabled["commands"]))
            self.assertFalse(MUTATIONS.intersection(disabled["commands"]))
            for key in FLAGS + ("metro_port",):
                self.assertNotIn(key, disabled)
            for cmd in ["diagnostic_report", "data_sources"]:
                with self.assertRaisesRegex(EngineError, "^stale_generation$"):
                    run.manage(cmd)
                with self.assertRaisesRegex(EngineError, "^unsupported$"):
                    fresh.manage(cmd)

    def test_report_distinguishes_an_external_signal_and_forced_stop(self):
        run = self.open("diagnostics", diagnostics=True)
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.manage("diagnostic_report", args={"path": "unauthorized"})
        self.assertTrue(run.tap("crash")["dispatched"])
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        evidence = run.manage("diagnostic_report")
        self.assertEqual(evidence["generation"], run.target["generation"])
        self.assertEqual(evidence["signal"], int(signal.SIGKILL))
        self.assertFalse(evidence["forced"])
        self.assertEqual(evidence["assessment"], "signaled")
        self.assertEqual(evidence["reason"], "app_exit")
        self.assertNotIn(str(self.root), json.dumps(evidence))
        forced = self.open("ignore-stop", diagnostics=True)
        self.stop(forced)
        evidence = forced.manage("diagnostic_report")
        self.assertTrue(evidence["forced"])
        self.assertEqual(evidence["signal"], int(signal.SIGKILL))
        self.assertEqual(evidence["assessment"], "requested")

    def test_tool_arguments_fail_before_receipt_admission(self):
        base = self.inspect()
        ticket = self.client.reserve()
        invalid = [
            {"metro_port": 8081, "offline": True},
            {"offline": True, "loopback_port": 8081, "metro_port": 8082},
            {"offline": True, "loopback_port": 8081, "metro_port": 8081, "loopback_proxy": True},
            {"offline": False, "capture_network": True, "loopback_port": 8081},
            {"offline": True, "loopback_proxy": True},
        ]
        for key in FLAGS:
            invalid.extend([{key: "true"}, {key: 1, "offline": True}, {key: None, "offline": True}])
        for args in invalid:
            with self.subTest(args=args), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(base, **args), ticket=ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.assertEqual(self.client.manage("list"), [])


if __name__ == "__main__":
    unittest.main()
