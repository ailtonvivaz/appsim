"""Local background fetch callbacks. Never register with a delivery service."""
import json
import secrets
import time
import unittest

from app_lifecycle import NATIVE
from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


class Notifications(EngineCase):
    def start(self, offline=True, delegate=True):
        if delegate:
            build = self.client.manage("inspect", args={"path": str(NATIVE)})["build"]
            args = dict(path=str(NATIVE), build=build, name=secrets.token_hex(4))
        else:
            args = self.inspect()
        args["offline"] = offline
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        if delegate:
            self.assertTrue(run.tap("start")["dispatched"])
        return run

    def observe(self, run, count, result, available=True):
        status = run.call("notification_status")
        self.assertEqual(status, dict(available=available, deliveries=count, result=result))

    def send(self, run, example):
        args = {"data": {"example": example}}
        ticket = run.client.reserve()
        self.assertTrue(run.call("background_notification", args, ticket)["dispatched"])
        return ticket

    def phase(self, run, value):
        self.assertTrue(run.call("app_state", {"value": value}, run.client.reserve())["dispatched"])

    def test_connected_driver_and_no_legacy_fallback(self):
        normal = self.start(offline=False)
        self.observe(normal, 0, "idle")
        self.phase(normal, "background")
        self.send(normal, "double")
        until(lambda: normal.call("notification_status")["deliveries"] == 1)
        other = self.start(delegate=False)
        self.observe(other, 0, "idle", available=False)
        self.phase(other, "background")
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.send(other, "double")

    def test_authorization_replay_redaction_and_first_completion(self):
        run = self.start()
        hello = run.call("hello")
        self.assertTrue({"notification_status", "background_notification"} <= set(hello["commands"]))
        self.assertEqual(hello["fidelity"]["background_notification"], "simulated_fetch")
        self.assertEqual(run.manage("status")["fidelity"]["background_notification"], "simulated_fetch")
        self.observe(run, 0, "idle")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.send(run, "double")
        self.phase(run, "background")
        grant = run.manage("grant", args={"role":"observer"})
        observer = Run(Client(CLI, grant["auth"]), run.target, self.root)
        self.addCleanup(observer.disconnect)
        with self.assertRaisesRegex(EngineError, "^denied$"):
            self.send(observer, "double")
        for bad in ({}, {"data":{"aps":"alert"}}, {"data":{"item":[]}}, {"data":{"field":"x"*4096}},
                    {"data":{}, "value":"extra"}, {"data": None}):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("background_notification", bad, self.client.reserve())
        self.observe(observer, 0, "idle")
        secret = secrets.token_hex(24)
        data = {"data":{"example":"double","check":secret}}
        ticket = self.client.reserve()
        self.assertTrue(run.call("background_notification", data, ticket)["dispatched"])
        replay = run.call("background_notification", data, ticket)
        self.assertEqual(replay["state"], "complete")
        self.assertNotIn(secret, json.dumps(replay))
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            run.call("background_notification", {"data":{}}, ticket)
        self.observe(observer, 1, "new_data")
        self.assertEqual([n["id"] for n in run.call("tree")["nodes"]], ["appsim.home.app"])
        self.phase(run, "foreground")
        self.assertEqual(node(run.call("tree"), "fetch")["label"], "D")
        self.observe(observer, 1, "new_data")
        for file in self.root.glob("registry.sqlite*"):
            self.assertNotIn(secret.encode(), file.read_bytes())

    def test_late_completions_do_not_cross_deliveries_or_instances(self):
        run, sibling = self.start(), self.start()
        self.phase(run, "background")
        self.send(run, "old")
        self.observe(run, 1, "no_data")
        self.send(run, "delayed")
        self.observe(run, 2, "pending")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.send(run, "double")
        self.phase(run, "foreground")
        until(lambda: run.call("notification_status")["result"] != "pending")
        self.observe(run, 2, "no_data")
        self.assertEqual(node(run.call("tree"), "fetch")["label"], "OA")
        self.observe(sibling, 0, "idle")
        self.assertEqual(node(sibling.call("tree"), "fetch")["label"], "None")

    def test_expiry_releases_the_pending_slot(self):
        run = self.start()
        self.phase(run, "background")
        self.send(run, "hold")
        self.observe(run, 1, "pending")
        start = time.monotonic()
        for _ in range(3):
            time.sleep(8)
            run.manage("renew", ticket=self.client.reserve())
            self.observe(run, 1, "pending")
        until(lambda: run.call("notification_status")["result"] == "expired", timeout=9)
        self.assertGreaterEqual(time.monotonic() - start, 29)
        self.send(run, "other")
        self.observe(run, 2, "failed")
        self.phase(run, "foreground")
        self.assertEqual(node(run.call("tree"), "fetch")["label"], "HF")


if __name__ == "__main__":
    unittest.main(verbosity=2)
