"""App-observed simulation controls in disposable Mac processes."""

from contextlib import closing
import json
import secrets
import sqlite3
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until


class Simulation(EngineCase):
    def app(self):
        path = ROOT / "build/fixtures/simulation/Simulation.app"
        inspection = self.client.manage("inspect", args={"path": str(path)})
        return {"path": str(path), "build": inspection["build"]}

    def start(self):
        args = dict(self.app(), name=secrets.token_hex(5), history=True)
        return self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()

    def change(self, run, command, **args):
        ticket = self.client.reserve()
        receipt = run.call(command, args, ticket)
        self.assertTrue(receipt["dispatched"])
        self.assertEqual(set(receipt), {"dispatched", "sequence"})
        return ticket

    def read_state(self, run):
        self.assertTrue(run.tap("read")["dispatched"])
        tree = run.call("tree")
        return {key: node(tree, key)["label"]
                for key in ("board", "camera", "coordinates", "route", "traits")}

    def test_window_traits_and_dynamic_type_are_instance_local(self):
        run = self.start()
        other = self.start()
        commands = run.call("hello")["commands"]
        for name in ("look", "appearance", "text_size", "location", "permissions",
                     "permission", "clipboard", "set_clipboard", "open"):
            self.assertIn(name, commands)
        initial = run.call("look")
        self.assertEqual(initial["size"], [initial["geometry"]["width"], initial["geometry"]["height"]])
        self.assertEqual(len(initial["safeArea"]), 4)
        self.assertEqual(initial["model"], "iPhone")
        self.assertEqual(initial["machine"], "iPhone18,1")
        self.assertEqual(initial["idiom"], 0)
        self.change(run, "appearance", value="dark")
        self.change(run, "text_size", value="XL")
        until(lambda: run.call("look")["style"] == "dark")
        until(lambda: run.call("look")["text"] == "UICTContentSizeCategoryXL")
        self.assertEqual(self.read_state(run)["traits"], "dark UICTContentSizeCategoryXL")
        self.assertEqual(other.call("look")["style"], initial["style"])
        self.assertEqual(other.call("look")["text"], initial["text"])
        self.change(run, "appearance", value="light")
        self.change(run, "text_size", value="L")
        until(lambda: run.call("look")["style"] == "light")
        until(lambda: run.call("look")["text"] == "UICTContentSizeCategoryL")
        self.assertEqual(self.read_state(run)["traits"], "light UICTContentSizeCategoryL")

    def test_permission_and_location_reach_the_app_without_hardware(self):
        run = self.start()
        sibling = self.start()
        first = run.call("permissions")
        self.assertEqual(first["states"]["camera"], "undetermined")
        self.assertEqual(first["waiting"], [])
        self.assertEqual(first["next"], "undetermined")
        self.change(run, "permission", name="camera", value="granted")
        self.change(run, "location", lat=12.3456, lon=-56.7891)
        initial = self.read_state(run)
        self.assertEqual(initial["camera"], "3")
        self.assertEqual(initial["coordinates"], "Unavailable")
        self.change(run, "permission", name="location", value="granted")
        self.assertEqual(self.read_state(run)["coordinates"], "12.3456 -56.7891")
        self.change(run, "permission", name="location", value="granted_approximate")
        self.assertEqual(run.call("permissions")["states"]["location"], "granted_approximate")
        self.assertEqual(self.read_state(run)["coordinates"], "12.3500 -56.8000")
        self.change(run, "permission", name="*", value="denied")
        self.assertEqual(run.call("permissions")["next"], "denied")
        self.change(run, "permission", name="*", value="undetermined")
        self.assertEqual(run.call("permissions")["states"], first["states"])
        self.assertEqual(sibling.call("permissions")["states"], first["states"])
        self.assertEqual(self.read_state(sibling)["camera"], "0")
        self.assertEqual(self.read_state(sibling)["coordinates"], "Unavailable")

    def test_text_board_is_two_way_ephemeral_and_redacted(self):
        run = self.start()
        other = self.start()
        self.assertEqual(run.call("clipboard")["text"], "")
        self.assertEqual(other.call("clipboard")["text"], "")
        self.change(run, "set_clipboard", text="client-🍊")
        self.assertEqual(self.read_state(run)["board"], "From client")
        self.assertEqual(self.read_state(other)["board"], "Empty")
        self.assertTrue(run.tap("copy")["dispatched"])
        self.assertEqual(run.call("clipboard")["text"], "from-app")
        payload = "board-canary" + "x" * (8192 - len("board-canary"))
        ticket = self.change(run, "set_clipboard", text=payload)
        self.assertEqual(run.call("clipboard")["text"], payload)
        self.assertNotIn("board-canary", json.dumps(self.client.manage("operation", ticket=ticket)))
        self.assertNotIn("board-canary", json.dumps(run.manage("history")))
        self.assertEqual(other.call("clipboard")["text"], "")
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            self.assertNotIn("board-canary", "\n".join(db.iterdump()))
        target = run.manage("relaunch", args=self.app(), ticket=self.client.reserve())
        self.runs.remove(run)
        reopened = self.track(target).ready()
        self.assertEqual(reopened.call("clipboard")["text"], "")
        self.assertEqual(self.read_state(reopened)["board"], "Empty")

    def test_deep_link_only_reaches_registered_local_scene_once(self):
        run = self.start()
        other = self.start()
        url = "appsim-test://local/show?marker=link-canary"
        ticket = self.change(run, "open", url=url)
        self.assertEqual(run.call("open", {"url": url}, ticket)["state"], "complete")
        self.assertEqual(self.read_state(run)["route"], "Received 1")
        self.assertEqual(self.read_state(other)["route"], "No links")
        for value in ("undeclared-test://other", "https://invalid.invalid/", "file:///not-a-fixture",
                      "appsim-test://user:password@local/show", "appsim-test://local/\nshow",
                      "appsim-test://local/" + "x" * 2048):
            with self.assertRaisesRegex(EngineError, "^(unsupported|invalid_request)$"):
                run.call("open", {"url": value}, self.client.reserve())
        self.assertEqual(self.read_state(run)["route"], "Received 1")
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            self.assertNotIn("link-canary", "\n".join(db.iterdump()))

    def test_permissions_and_arguments_are_checked_before_mutation(self):
        run = self.start()
        viewer = Client(CLI, run.manage("grant", args={"role": "observer"})["auth"])
        spectator = Run(viewer, run.target, self.root)
        try:
            self.assertEqual(spectator.call("permissions")["states"]["camera"], "undetermined")
            self.change(run, "set_clipboard", text="for-driver")
            with self.assertRaisesRegex(EngineError, "^denied$"):
                spectator.call("clipboard")
            for command, args in (("permission", {"name":"camera", "value":"granted"}),
                                  ("set_clipboard", {"text":"hidden"}),
                                  ("location", {"lat":10, "lon":0}),
                                  ("open", {"url":"appsim-test://local/show"}),
                                  ("appearance", {"value":"dark"}),
                                  ("text_size", {"value":"XXL"})):
                with self.assertRaisesRegex(EngineError, "^denied$"):
                    spectator.call(command, args, viewer.reserve())
            self.assertEqual(run.call("clipboard")["text"], "for-driver")
            self.change(run, "set_clipboard", text="")
        finally:
            spectator.disconnect()
        for command, args in (("location", {"lat":90.01, "lon":20}),
                              ("location", {"lat":0, "lon":True}),
                              ("location", {"lat":40, "lon":-181}),
                              ("set_clipboard", {"text":"x" * 8193}),
                              ("appearance", {"value":"dim"}),
                              ("text_size", {"value":"random"}),
                              ("permission", {"name":"location", "value":"limited"}),
                              ("permission", {"name":"*", "value":"provisional"})):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call(command, args, self.client.reserve())
        state = self.read_state(run)
        self.assertEqual(state["board"], "Empty")
        self.assertEqual(state["route"], "No links")
        self.assertEqual(state["camera"], "0")
        self.assertEqual(state["coordinates"], "Unavailable")


if __name__ == "__main__":
    unittest.main(verbosity=2)
