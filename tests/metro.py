"""Optional local integration. Uses an isolated React Native development server."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import select
import subprocess
from threading import Event
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, until


def line(process, timeout):
    if not select.select([process.stdout], [], [], timeout)[0]:
        raise AssertionError("Metro client deadline")
    data = process.stdout.readline(1024)
    if not data.endswith(b"\n"):
        raise AssertionError("Metro client stopped")
    return data.decode().strip()


def close(process):
    if not process.stdin.closed:
        process.stdin.close()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.terminate()
        process.wait(timeout=5)
    finally:
        process.stdout.close()


def labels(run):
    return {item.get("id"): item.get("label") for item in run.call("tree")["nodes"]}


@contextmanager
def keep_alive(first):
    # Staging a second set of simulator frameworks can take longer than
    # one lease on a busy host. Renew only fully launched instances.
    live = [first]
    done = Event()

    def renew():
        while not done.wait(7):
            for run in tuple(live):
                run.manage("renew", ticket=run.client.reserve())

    with ThreadPoolExecutor(max_workers=1) as pool:
        task = pool.submit(renew)
        try:
            yield live
        finally:
            done.set()
            task.result()


@unittest.skipUnless((ROOT / "build/fixtures/metro/Counter.app").is_dir(),
                     "Build the optional Metro fixture first")
class Metro(EngineCase):
    @classmethod
    def setUpClass(cls):
        server = subprocess.Popen(["node", ROOT / "fixtures/Metro/server.cjs", "--pipe", "--refresh"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        cls.server = server
        cls.addClassCleanup(close, server)
        cls.port = json.loads(line(server, 90))["port"]

    def start(self, mode, enabled=True):
        args = dict(self.inspect(mode), offline=True, loopback_port=self.port)
        if enabled:
            args["metro_port"] = self.port
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertEqual(hello["loopback_port"], self.port)
        self.assertIs(hello["offline"], True)
        for command in ("metro", "metro_reload"):
            self.assertEqual(command in hello["commands"], enabled)
        if enabled:
            self.assertEqual(hello["metro_port"], self.port)
            self.assertTrue(hello["metro_app_id"])
            self.assertEqual(hello["fidelity"]["metro"], "react_native_dev_server")
        else:
            self.assertNotIn("metro_port", hello)
            self.assertNotIn("metro_app_id", hello)
            self.assertNotIn("metro", hello["fidelity"])
        return run

    def test_launch_requires_a_single_explicit_offline_endpoint(self):
        args = dict(self.inspect(), offline=True, metro_port=self.port, loopback_port=self.port)
        for invalid in (dict(offline=False), dict(metro_port=None), dict(metro_port=0),
                        dict(metro_port=True), dict(loopback_proxy=True),
                        dict(loopback_port=1 if self.port != 1 else 2)):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(args, **invalid), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        disabled = self.start("normal", enabled=False)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            disabled.call("metro")
        native = self.start("normal")
        status = native.call("metro")
        self.assertEqual(status["state"], "unavailable")
        self.assertEqual(status["revision"], 0)
        self.assertIs(status["can_reload"], False)
        self.assertNotIn("inspector_device_id", status)

    def test_local_file_bundle_stays_embedded_even_with_running_metro(self):
        run = self.start("react-native")
        until(lambda: labels(run).get("count") == "0")
        status = run.call("metro")
        self.assertEqual(status["state"], "bundled")
        self.assertGreater(status["revision"], 0)
        self.assertIs(status["can_reload"], False)
        self.assertNotIn("inspector_device_id", status)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("metro_reload", {"revision": status["revision"]}, self.client.reserve())
        self.assertIs(run.tap("increment")["dispatched"], True)
        until(lambda: labels(run).get("count") == "1")

    def development(self, run, after=0):
        def ready():
            current = run.call("metro")
            return (current["state"] == "development" and current["revision"] > after and
                    current.get("inspector_device_id") and labels(run).get("mode") == "Development")
        try:
            until(ready, timeout=15)
        except AssertionError:
            status = run.call("metro")
            self.fail(f"Observed {status['state']}, load {status['revision']}, "
                      f"inspector hint {'inspector_device_id' in status}, "
                      f"rendered development label {labels(run).get('mode') == 'Development'}")
        status = run.call("metro")
        self.assertEqual(set(status), {"sequence", "state", "revision", "can_reload",
                                       "inspector_device_id"})
        self.assertRegex(status["inspector_device_id"], "^[0-9a-f]{32}$")
        self.assertIs(status["can_reload"], True)
        return status

    def console(self, run, status, loaded, other=None):
        info = run.call("hello")
        hello = {key: info[key] for key in ("metro_port", "loopback_port", "offline",
                                            "can_drive", "commands", "fidelity", "metro_app_id")}
        listener = subprocess.Popen(["node", ROOT / "tests/metro-listen.mjs"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            listener.stdin.write(json.dumps(dict(hello=hello, status=status,
                                                loaded=loaded)).encode())
            listener.stdin.close()
            self.assertEqual(line(listener, 10), "ready")
            if other:
                other.tap("emit")
                until(lambda: labels(other).get("emit") == "Emit 1")
            run.tap("emit")
            until(lambda: labels(run).get("emit") == "Emit 1")
            self.assertEqual(line(listener, 5), "seen")
            self.assertEqual(listener.wait(timeout=5), 0)
        finally:
            close(listener)

    def test_same_bundle_console_identity_and_process_local_reload(self):
        first = self.start("metro")
        with keep_alive(first) as live:
            self.compare(first, live)

    def test_fast_refresh_preserves_component_state(self):
        run = self.start("metro")
        with keep_alive(run):
            before = self.development(run)
            initial = labels(run)
            self.assertEqual(initial["message"], "Before edit")
            self.assertEqual(initial["emit"], "Emit 0")
            run.tap("emit")
            until(lambda: labels(run).get("emit") == "Emit 1")
            self.server.stdin.write(b"refresh\n")
            self.server.stdin.flush()
            self.assertEqual(json.loads(line(self.server, 5)), {"updated": True})
            until(lambda: labels(run).get("message") == "After edit", timeout=15)
            # The accessibility tree can update while React Native's
            # transient refresh indicator is still being dismissed.
            self.assertTrue(run.call("settle", {"quiet_ms": 1000})["stable"])
            refreshed = labels(run)
            self.assertEqual(refreshed["message"], "After edit")
            self.assertEqual(refreshed["emit"], "Emit 1")
            self.assertEqual(refreshed["loaded"], initial["loaded"])
            after = run.call("metro")
            self.assertEqual(after["state"], "development")
            self.assertEqual(after["revision"], before["revision"])
            self.assertEqual(after["inspector_device_id"], before["inspector_device_id"])
            self.assertTrue(run.tap("emit")["dispatched"])
            until(lambda: labels(run).get("emit") == "Emit 2")
            self.assertEqual(run.call("metro")["revision"], before["revision"])

    def compare(self, first, live):
        before = self.development(first)
        initial = labels(first)["loaded"]
        second = self.start("metro")
        live.append(second)
        peer = self.development(second)
        self.assertNotEqual(before["inspector_device_id"], peer["inspector_device_id"])
        self.assertNotEqual(first.call("hello")["metro_app_id"], second.call("hello")["metro_app_id"])
        self.assertNotEqual(initial, labels(second)["loaded"])
        for role in ("observer", "driver"):
            grant = first.manage("grant", args={"role": role})
            client = Run(Client(CLI, grant["auth"]), first.target, self.root)
            try:
                self.assertEqual(client.call("hello")["metro_port"], self.port)
                if role == "observer":
                    with self.assertRaisesRegex(EngineError, "^denied$"):
                        client.call("metro")
                    ticket = client.client.reserve()
                    with self.assertRaisesRegex(EngineError, "^denied$"):
                        client.call("metro_reload", {"revision": before["revision"]}, ticket)
                    client.client.manage("cancel", ticket=ticket)
                    continue
                self.assertEqual(client.call("metro")["revision"], before["revision"])
                self.console(client, before, initial, second)
                revision = {"revision": before["revision"]}
                ticket = client.client.reserve()
                result = client.call("metro_reload", revision, ticket)
                self.assertIs(result["dispatched"], True)
                after = self.development(first, before["revision"])
                self.assertEqual(after["inspector_device_id"], before["inspector_device_id"])
                until(lambda: labels(first).get("emit") == "Emit 0")
                self.assertNotEqual(labels(first)["loaded"], initial)
                self.assertEqual(client.call("metro_reload", revision, ticket)["state"], "complete")
                with self.assertRaisesRegex(EngineError, "^stale_target$"):
                    client.call("metro_reload", revision, client.client.reserve())
                self.assertEqual(client.call("metro")["revision"], after["revision"])
                self.assertEqual(second.call("metro")["revision"], peer["revision"])
                self.assertEqual(labels(second)["emit"], "Emit 1")
                self.console(client, after, labels(first)["loaded"])
            finally:
                client.disconnect()


if __name__ == "__main__":
    unittest.main()
