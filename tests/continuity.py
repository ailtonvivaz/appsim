"""Check which state belongs to an instance, a generation, or a control connection."""

import secrets
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until


class Continuity(EngineCase):
    def pair(self, fixture):
        path = str(ROOT / "build/fixtures" / fixture)
        build = self.client.manage("inspect", args={"path": path})["build"]
        self.source = {"path": path, "build": build}

        def start():
            args = dict(self.source, name=secrets.token_hex(5), offline=True)
            target = self.client.manage("launch", args=args, ticket=self.client.reserve())
            return self.track(target).ready()

        primary, sibling = start(), start()
        self.assertNotEqual(primary.target["instance"], sibling.target["instance"])
        primary.manage("renew", ticket=self.client.reserve())
        return primary, sibling

    def change(self, run, command, **args):
        ticket = run.client.reserve()
        self.assertIs(run.call(command, args, ticket)["dispatched"], True)
        return ticket

    def state(self, run, expected):
        report = run.call("lifecycle")
        self.assertEqual(report["state"], expected)
        self.assertIs(report["simulated"], True)
        self.assertIs(report["processSuspended"], False)

    def restart_from_background(self, old, sibling):
        self.change(old, "app_state", value="background")
        self.state(old, "background")
        self.state(sibling, "foreground")
        sibling.manage("renew", ticket=self.client.reserve())
        old.disconnect()
        old.manage("stop")
        exited = self.client.wait(old.target, lambda s: s["stage"] == "exited")
        self.assertEqual((exited["cleanup"], exited["storage"]), ("complete", "retained"))

        # The terminal status may be visible before the supervisor releases
        # the instance. Wait through management without probing files or PIDs.
        def released():
            try:
                return not old.manage("reconcile").get("held", False)
            except EngineError as error:
                if str(error) != "busy":
                    raise
                return False

        until(released)
        target = old.manage("relaunch", args=self.source, ticket=self.client.reserve())
        self.runs.remove(old)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], old.target["instance"])
        self.assertNotEqual(fresh.target["generation"], old.target["generation"])
        hello = fresh.call("hello")
        self.assertEqual(hello["generation"], fresh.target["generation"])
        self.assertEqual(hello["build"], self.source["build"])
        self.assertIs(hello["offline"], True)
        prior = old.manage("previous")
        self.assertEqual((prior["generation"], prior["stage"]), (old.target["generation"], "exited"))
        self.state(fresh, "foreground")
        self.assertEqual(fresh.call("clipboard")["text"], "")
        self.assertEqual(sibling.call("hello")["generation"], sibling.target["generation"])
        self.state(sibling, "foreground")
        return fresh

    def counter(self, run, live, saved, board, camera):
        tree = run.call("tree")
        self.assertEqual(node(tree, "count")["label"], str(live))
        self.assertEqual(node(tree, "stored")["label"], f"preferences {saved} key {saved}")
        self.assertEqual(run.call("clipboard")["text"], board)
        self.assertEqual(run.call("permissions")["states"]["camera"], camera)

    def test_reconnect_preserves_unsaved_edits_but_relaunch_restores_only_saved_data(self):
        primary, sibling = self.pair("normal/Counter.app")
        for run, saved, camera in ((primary, 1, "granted"), (sibling, 2, "denied")):
            for _ in range(saved):
                self.assertTrue(run.tap("increment")["dispatched"])
            self.assertTrue(run.tap("save")["dispatched"])
            self.assertTrue(run.tap("increment")["dispatched"])
            self.change(run, "permission", name="camera", value=camera)
        ticket = self.change(primary, "set_clipboard", text="first")
        self.change(sibling, "set_clipboard", text="second")
        self.change(primary, "app_state", value="background")
        primary.disconnect()
        self.state(primary, "background")
        self.assertEqual([n["id"] for n in primary.call("tree")["nodes"]], ["appsim.home.app"])
        self.assertEqual(primary.call("clipboard")["text"], "first")
        self.assertEqual(primary.call("permissions")["states"]["camera"], "granted")
        self.change(primary, "app_state", value="foreground")
        self.state(primary, "foreground")
        self.counter(primary, 2, 1, "first", "granted")
        self.counter(sibling, 3, 2, "second", "denied")

        # Leave a previously authorized control connection open across restart.
        grant = primary.manage("grant", args={"role": "driver"})
        driver = Run(Client(CLI, grant["auth"]), primary.target, self.root)
        try:
            self.assertEqual(driver.call("clipboard")["text"], "first")
            fresh = self.restart_from_background(primary, sibling)
            with self.assertRaisesRegex(EngineError, "^stale_generation$"):
                driver.call("set_clipboard", {"text": "stale"}, driver.client.reserve())
            with self.assertRaisesRegex(EngineError, "^denied$"):
                driver.client.manage("status", fresh.target)
            with self.assertRaisesRegex(EngineError, "^conflict$"):
                fresh.call("set_clipboard", {"text": "first"}, ticket)
            receipt = self.client.manage("operation", ticket=ticket)
            self.assertEqual((receipt["state"], receipt["generation"]), ("complete", primary.target["generation"]))
        finally:
            driver.disconnect()
        self.counter(fresh, 0, 1, "", "granted")
        self.counter(sibling, 3, 2, "second", "denied")

        # Read the sibling's saved data from a new process too. Its old label
        # alone would miss a write into the wrong instance's backing store.
        self.change(fresh, "set_clipboard", text="third")
        sibling_fresh = self.restart_from_background(sibling, fresh)
        self.counter(sibling_fresh, 0, 2, "", "denied")
        self.counter(fresh, 0, 1, "third", "granted")

    def observed(self, run):
        self.assertTrue(run.tap("read")["dispatched"])
        tree = run.call("tree")
        return {key: node(tree, key)["label"] for key in ("board", "camera", "coordinates", "route")}

    def test_app_sees_persistent_camera_choice_and_generation_local_location(self):
        primary, sibling = self.pair("simulation/Simulation.app")
        self.change(primary, "permission", name="location", value="once")
        self.change(primary, "permission", name="camera", value="granted")
        self.change(primary, "location", lat=10.25, lon=-11.75)
        self.change(primary, "set_clipboard", text="client-🍊")
        self.change(primary, "open", url="appsim-test://local/show")
        self.change(sibling, "permission", name="camera", value="denied")
        self.change(sibling, "permission", name="location", value="granted")
        self.change(sibling, "location", lat=-30.25, lon=40.75)
        self.assertTrue(sibling.tap("copy")["dispatched"])
        expected = {"board": "From client", "camera": "3", "coordinates": "10.2500 -11.7500",
                    "route": "Received 1"}
        other = {"board": "From app", "camera": "2", "coordinates": "-30.2500 40.7500",
                 "route": "No links"}
        self.assertEqual(self.observed(primary), expected)
        self.assertEqual(self.observed(sibling), other)
        self.change(primary, "app_state", value="background")
        self.state(primary, "background")
        self.change(primary, "app_state", value="foreground")
        self.state(primary, "foreground")
        self.assertEqual(primary.call("permissions")["states"]["location"], "once")
        self.assertEqual(self.observed(primary), expected)

        fresh = self.restart_from_background(primary, sibling)
        states = fresh.call("permissions")["states"]
        self.assertEqual((states["camera"], states["location"]), ("granted", "undetermined"))
        reset = {"board": "Empty", "camera": "3", "coordinates": "Unavailable", "route": "No links"}
        self.assertEqual(self.observed(fresh), reset)
        # Granting access again must not expose a coordinate from the old process.
        self.change(fresh, "permission", name="location", value="granted")
        self.assertEqual(self.observed(fresh), reset)
        self.change(fresh, "location", lat=1.25, lon=2.5)
        self.assertEqual(self.observed(fresh), dict(reset, coordinates="1.2500 2.5000"))
        self.assertEqual(sibling.call("clipboard")["text"], "from-app")
        self.assertEqual(self.observed(sibling), other)


if __name__ == "__main__":
    unittest.main(verbosity=2)
