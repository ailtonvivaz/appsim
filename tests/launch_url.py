"""Offline URL delivery for scenes and SwiftUI. The legacy host probe is separate."""

import hashlib
import secrets
import time
import unittest
from urllib.parse import quote

from lifecycle import EngineCase, EngineError, until


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def link():
    # Escaped delimiters, UTF-8 and a literal percent expose double decoding.
    value = "Café +&/#=%2F " + secrets.token_hex(10)
    url = "appsim-launch://fixture/show?value=" + quote(value, safe="") + "&end=1"
    return url, value


class LaunchURLCase(EngineCase):
    def observe(self, run, events="idle", payload=None):
        raw, value = (digest(item) for item in payload) if payload else ("none", "none")
        expected = {"events": [events], "raw": [raw], "value": [value]}
        deadline = time.monotonic() + 4
        settled = None
        while True:
            nodes = run.call("tree")["nodes"]
            observed = {key: [n.get("label") for n in nodes if n.get("id") == key] for key in expected}
            now = time.monotonic()
            if observed == expected:
                # Include a quiet interval to catch an erroneous extra warm
                # callback dispatched immediately after the app becomes ready.
                if settled is None:
                    settled = now
                if now - settled >= 0.25:
                    return
            elif settled is not None or now >= deadline:
                # Even a broken app or transport must not echo a URL into CI.
                errors = [key for key in expected if observed[key] != expected[key]]
                self.fail(f"Expected callback sequence {events!r}, mismatched fields {errors}")
            time.sleep(0.03)

    def start(self, mode, payload=None):
        args = dict(self.inspect("launch-url-" + mode), offline=True)
        if payload:
            args["initial_url"] = payload[0]
        ticket = self.client.reserve()
        run = self.track(self.client.manage("launch", args=args, ticket=ticket)).ready()
        self.assertIs(run.call("hello")["offline"], True)
        return run, args, ticket

    def restart(self, previous, source, payload=None):
        previous.disconnect()
        previous.manage("stop")
        self.client.wait(previous.target, lambda status: status["stage"] == "exited")

        def released():
            try:
                return not previous.manage("reconcile").get("held", False)
            except EngineError as error:
                if str(error) != "busy":
                    raise
                return False

        until(released)
        args = {key: source[key] for key in ("path", "build")}
        if payload:
            args["initial_url"] = payload[0]
        target = previous.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(previous)
        run = self.track(target).ready()
        self.assertEqual(run.target["instance"], previous.target["instance"])
        self.assertNotEqual(run.target["generation"], previous.target["generation"])
        self.assertIs(run.call("hello")["offline"], True)
        return run

    def exercise(self, mode):
        cold, warm, next_cold = link(), link(), link()
        run, args, ticket = self.start(mode, cold)
        self.observe(run, mode, cold)

        # Reading the same receipt must never route the URL again.
        replay = self.client.manage("launch", args=args, ticket=ticket)
        self.assertEqual(replay["generation"], run.target["generation"])
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.client.manage("launch", args=dict(args, initial_url=warm[0]), ticket=ticket)
        self.observe(run, mode, cold)

        open_ticket = self.client.reserve()
        self.assertIs(run.call("open", {"url": warm[0]}, open_ticket)["dispatched"], True)
        # SwiftUI has one handler. Only the explicit open may reach it again.
        event = "swiftui" if mode == "swiftui" else mode + ".open"
        self.observe(run, mode + " " + event, warm)
        self.assertEqual(run.call("open", {"url": warm[0]}, open_ticket)["state"], "complete")
        self.observe(run, mode + " " + event, warm)

        fresh = self.restart(run, args)
        self.observe(fresh)
        final = self.restart(fresh, args, next_cold)
        self.observe(final, mode, next_cold)

        # The fixture never saves URLs. Check the raw registry, including
        # any uncheckpointed transactions, without printing the canaries.
        for path in self.root.glob("registry.sqlite*"):
            data = path.read_bytes()
            for _, value in (cold, warm, next_cold):
                marker = value.rsplit(" ", 1)[1].encode()
                self.assertFalse(marker in data, f"URL marker in {path.name}")


class LaunchURL(LaunchURLCase):
    def test_launch_without_url(self):
        for mode in ("scene", "swiftui"):
            with self.subTest(mode=mode):
                run, _, _ = self.start(mode)
                self.observe(run)

    def test_rejected_before_admission(self):
        ticket = self.client.reserve()
        args = dict(self.inspect("launch-url-scene"), offline=True)
        probe = self.client.manage("inspect", args={"path": args["path"]})
        self.assertIs(probe["supports_initial_url"], True)
        for url, reason in (
            ("other-app://fixture", "unsupported"),
            ("app-settings:", "unsupported"),
            ("hTtPs://example.invalid", "unsupported"),
            (None, "invalid_request"),
            (7, "invalid_request"),
            ("", "invalid_request"),
            ("appsim-launch://user:pass@fixture", "invalid_request"),
            ("appsim-launch://fixture/\0", "invalid_request"),
            ("appsim-launch://fixture/%", "invalid_request"),
            ("appsim-launch://fixture/%x2", "invalid_request"),
            ("appsim-launch://fixture/with space", "invalid_request"),
            ("appsim-launch://fixture/" + "x" * 2048, "invalid_request"),
        ):
            with self.subTest(kind=reason):
                with self.assertRaisesRegex(EngineError, "^" + reason + "$"):
                    self.track(self.client.manage("launch", ticket=ticket,
                                                  args=dict(args, initial_url=url)))
                self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")

        legacy = dict(self.inspect("launch-url-delegate"), offline=True)
        probe = self.client.manage("inspect", args={"path": legacy["path"]})
        self.assertIs(probe["supports_initial_url"], False)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.track(self.client.manage("launch", ticket=ticket,
                                          args=dict(legacy, initial_url=link()[0])))
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.assertEqual(self.client.manage("list"), [])

    def test_limit_and_case_insensitive_scheme(self):
        prefix = "AppSim-LaUnCh://fixture/?value="
        value = "a" * (2048 - len(prefix))
        payload = (prefix + value, value)
        run, _, _ = self.start("scene", payload)
        self.observe(run, "scene", payload)
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            run.call("open", {"url": "app-settings:"}, ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")

    def test_scene(self):
        self.exercise("scene")

    def test_swiftui(self):
        self.exercise("swiftui")


if __name__ == "__main__":
    unittest.main()
