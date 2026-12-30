"""Simulated app transitions and app-observed events on the local host."""

import secrets
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until


NATIVE = ROOT / "build/fixtures/lifecycle/Lifecycle.app"
REACT = ROOT / "build/fixtures/lifecycle-react-native/Counter.app"


class AppLifecycle(EngineCase):
    def start(self, app=NATIVE):
        inspected = self.client.manage("inspect", args={"path": str(app)})
        args = {"path": str(app), "build": inspected["build"], "name": secrets.token_hex(5)}
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        return self.track(target).ready()

    def state(self, run, expected):
        report = run.call("lifecycle")
        self.assertEqual(report["state"], expected)
        self.assertIs(report["simulated"], True)
        self.assertIs(report["processSuspended"], False)
        self.assertIn(report["hostApplicationState"], ("active", "inactive", "background"))
        self.assertIn(report["hostSceneState"], ("active", "inactive", "background", "unattached"))
        self.assertGreater(report["geometry"]["width"], 0)
        return report

    def change(self, run, value):
        ticket = self.client.reserve()
        reply = run.call("app_state", {"value": value}, ticket)
        self.assertEqual(set(reply), {"sequence", "dispatched"})
        self.assertIs(reply["dispatched"], True)
        self.state(run, value)
        return ticket

    def events(self, run, expected, states):
        tree = run.call("tree")
        self.assertEqual(node(tree, "recording")["label"], "Ready")
        for observer in ("app-events", "scene-events", "callbacks", "swift-events"):
            self.assertEqual(node(tree, observer)["label"], expected, observer)
        self.assertEqual(node(tree, "callback-states")["label"], states)
        self.assertEqual(node(tree, "app-callbacks")["label"], "None")

    def test_scene_callbacks_and_uikit_and_swiftui_notifications(self):
        run = self.start()
        hello = run.call("hello")
        self.assertIn("app_state", hello["commands"])
        self.assertIn("lifecycle", hello["commands"])
        initial = self.state(run, "foreground")
        self.assertTrue(run.tap("start")["dispatched"])
        self.change(run, "foreground")
        self.events(run, "None", "None")
        ticket = self.change(run, "background")
        self.assertEqual([n["id"] for n in run.call("tree")["nodes"]], ["appsim.home.app"])
        # Neither ticket replay nor a separate request for the same state
        # should deliver a second round of notifications or callbacks.
        replay = run.call("app_state", {"value": "background"}, ticket)
        self.assertEqual(replay["state"], "complete")
        self.change(run, "background")
        self.assertEqual(run.tap("appsim.home.app")["app_state"], "foreground")
        self.state(run, "foreground")
        self.change(run, "foreground")
        self.events(run, "RBFA", "R11B22F11A00")
        self.assertGreater(run.call("geometry")["geometry"]["revision"], initial["geometry"]["revision"])
        # A second cycle exercises the persistent getter hooks.
        self.change(run, "background")
        self.change(run, "foreground")
        self.events(run, "RBFA" * 2, "R11B22F11A00" * 2)

    def test_state_is_instance_local_and_requires_drive_access(self):
        run = self.start()
        sibling = self.start()
        for app in (run, sibling):
            self.assertTrue(app.tap("start")["dispatched"])
        grant = run.manage("grant", args={"role": "observer"})
        observer = Run(Client(CLI, grant["auth"]), run.target, self.root)
        try:
            self.state(observer, "foreground")
            with self.assertRaisesRegex(EngineError, "^denied$"):
                observer.call("app_state", {"value": "background"}, observer.client.reserve())
            for args in ({}, {"value": "inactive"}, {"value": False}, {"value": "background", "force": True}):
                with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                    run.call("app_state", args, self.client.reserve())
            self.events(run, "None", "None")
            self.change(run, "background")
            self.state(observer, "background")
            self.state(sibling, "foreground")
            self.events(sibling, "None", "None")
            self.change(run, "foreground")
            self.events(sibling, "None", "None")
        finally:
            observer.disconnect()

    @unittest.skipUnless(REACT.is_dir(), "Optional React Native lifecycle fixture is not built")
    def test_react_native_app_state_listener(self):
        run = self.start(REACT)

        def label():
            return next((item.get("label") for item in run.call("tree")["nodes"]
                         if item.get("id") == "events"), None)

        until(lambda: label() == "Ready", timeout=12)
        self.assertTrue(run.tap("start")["dispatched"])
        until(lambda: label() == "Armed")
        self.change(run, "background")
        self.change(run, "background")
        self.change(run, "foreground")
        self.change(run, "foreground")
        # JS may present the accumulated events only on foregrounding.
        until(lambda: label() == "inactive/background/active", timeout=12)


if __name__ == "__main__":
    unittest.main(verbosity=2)
