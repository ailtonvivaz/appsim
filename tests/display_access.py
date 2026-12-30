"""Generation-local accessibility settings as seen by a UIKit and SwiftUI app."""
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, node, until
from counter import pixel


NAMES = ("reduce_motion", "reduce_transparency", "bold_text", "increase_contrast")


def override(enabled):
    return {"value": "on" if enabled else "off", "enabled": enabled}


class DisplayAccess(EngineCase):
    def start(self, profile="iphone-17-pro"):
        args = dict(self.inspect("display-access"), offline=True, profile=profile, language="en-US")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIn("display_setting", hello["commands"])
        self.assertEqual(hello["fidelity"]["display_setting"], "simulated")
        initial = self.settings(run)
        self.assertTrue(all(item["value"] == "system" for item in initial.values()))
        return run, initial

    def settings(self, run):
        look = run.call("look")
        states = look["display_settings"]
        self.assertEqual(set(states), set(NAMES))
        for item in states.values():
            self.assertEqual(set(item), {"value", "enabled"})
            self.assertIs(type(item["enabled"]), bool)
            self.assertIn(item["value"], ("system", "on", "off"))
            if item["value"] != "system":
                self.assertEqual(item, override(item["enabled"]))
        self.assertIs(look["reduceMotion"], states["reduce_motion"]["enabled"])
        return states

    def change(self, run, name, value):
        ticket = run.client.reserve()
        receipt = run.call("display_setting", {"name": name, "value": value}, ticket)
        self.assertEqual(set(receipt), {"dispatched", "sequence"})
        self.assertIs(receipt["dispatched"], True)
        return ticket

    def settled(self, run):
        self.assertIs(run.call("settle", {"quiet_ms": 200})["stable"], True)
        return run.call("tree")

    def marker(self, run, tree, key, expected):
        motion, transparency, bold, contrast = (expected[name]["enabled"] for name in NAMES)
        rgb = (210 if motion else 40, 190 if transparency else 75, 60 + 110 * bold + 55 * contrast)
        shot = run.call("shot", {"scale": 1})
        self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
        x, y = center(node(tree, key))
        observed = pixel(shot["data"], int(x), int(y))
        # The closest channel levels are 55 apart. Allow for color conversion.
        self.assertLessEqual(max(abs(a - b) for a, b in zip(observed, rgb)), 16,
                             (key, observed, rgb))

    def app(self, run, expected, counts, original_traits=None):
        self.assertEqual(self.settings(run), expected)
        tree = self.settled(run)
        for name in NAMES:
            text = "On" if expected[name]["enabled"] else "Off"
            self.assertEqual(node(tree, name)["label"], text, name)
            event = node(tree, name + "_changes")
            self.assertEqual(event["label"], str(counts.get(name, 0)), name)
            if counts.get(name):
                # The app saved the getter value inside the callback itself.
                self.assertEqual(event.get("value"), text, name)
        traits = {key: node(tree, key)["label"] for key in ("legibility", "contrast")}
        for name, key, on, off in (("bold_text", "legibility", "Bold", "Regular"),
                                   ("increase_contrast", "contrast", "High", "Normal")):
            state = expected[name]
            if state["value"] != "system":
                self.assertEqual(traits[key], on if state["enabled"] else off)
            elif original_traits is not None:
                # A system trait can be unspecified before any override.
                self.assertEqual(traits[key], original_traits[key])
        self.marker(run, tree, "marker", expected)
        return traits

    def test_effective_transitions_notify_once_and_system_restores_traits(self):
        run, system = self.start()
        traits = self.app(run, system, {})
        current = {key: override(system[key]["enabled"]) for key in NAMES}
        for key in NAMES:
            self.change(run, key, current[key]["value"])
        # Pinning an unchanged system value does not emit an event.
        self.app(run, current, {})
        counts = {}
        for key in NAMES:
            current[key] = override(not system[key]["enabled"])
            self.change(run, key, current[key]["value"])
            counts[key] = 1
            self.app(run, current, counts)
        for key in NAMES:
            self.change(run, key, current[key]["value"])
        self.app(run, current, counts)
        for key in reversed(NAMES):
            self.change(run, key, "system")
            counts[key] += 1
            current[key] = system[key]
            self.app(run, current, counts, traits)

    def test_swiftui_environment_updates_in_the_mounted_view(self):
        run, system = self.start()
        # Keep this assertion separate from the UIKit notification test.
        # SwiftUI must receive all changes without a new hosting controller.
        for phase, pattern in (("motion", (True, False, False, False)),
                               ("transparency", (True, True, False, False)),
                               ("motion off", (False, True, False, False)),
                               ("both off", (False, False, False, False)),
                               ("first", (True, False, True, False)),
                               ("inverse", (False, True, False, True)), ("reset", None)):
            states = system if pattern is None else dict(zip(NAMES, map(override, pattern)))
            for name in NAMES:
                self.change(run, name, states[name]["value"])
            with self.subTest(phase=phase):
                self.assertEqual(self.settings(run), states)
                tree = self.settled(run)
                fields = {item.get("id"): item.get("label") for item in tree["nodes"]}
                observed = {key: fields.get("swift_" + key) for key in NAMES}
                expected = {key: "On" if states[key]["enabled"] else "Off" for key in NAMES}
                self.assertEqual(observed, expected)
                self.marker(run, tree, "swift_marker", states)

    def rejected(self, run, fields, error):
        ticket = run.client.reserve()
        with self.assertRaisesRegex(EngineError, "^" + error + "$"):
            run.call("display_setting", fields, ticket)
        self.assertEqual(run.client.manage("operation", ticket=ticket)["state"], "reserved")
        run.client.manage("cancel", ticket=ticket)

    def test_driver_replay_cannot_undo_a_newer_change_and_observer_cannot_write(self):
        owner, system = self.start()
        name = "reduce_motion"
        forced = override(not system[name]["enabled"])
        args = {"name": name, "value": forced["value"]}
        for fields in ({}, {"name": name}, {"value": "on"}, dict(args, name="*"),
                       dict(args, name={"bold_text": None}), dict(args, value={"on": None}),
                       dict(args, value=True), dict(args, value="auto"), dict(args, extra=1)):
            self.rejected(owner, fields, "invalid_request")
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            owner.call("display_setting", args)
        owner.disconnect()
        self.app(owner, system, {})

        def peer(role):
            grant = owner.manage("grant", args={"role": role})
            return Run(Client(CLI, grant["auth"]), owner.target, self.root)

        observer, driver = peer("observer"), peer("driver")
        try:
            self.rejected(observer, args, "denied")
            ticket = self.change(driver, name, forced["value"])
            self.app(observer, dict(system, reduce_motion=forced), {name: 1})
            self.change(owner, name, "system")
            driver.disconnect()
            replay = driver.call("display_setting", args, ticket)
            self.assertEqual(replay["state"], "complete")
            with self.assertRaisesRegex(EngineError, "^conflict$"):
                driver.call("display_setting", dict(args, value="system"), ticket)
            self.app(observer, system, {name: 2})
        finally:
            driver.disconnect()
            observer.disconnect()

    def test_overrides_follow_rotation_and_end_with_the_generation(self):
        run, system = self.start("iphone-15-pro")
        sibling, other = self.start()
        traits = self.app(run, system, {})
        sibling_traits = self.app(sibling, other, {})
        forced = {key: override(not system[key]["enabled"]) for key in NAMES}
        for key in NAMES:
            self.change(run, key, forced[key]["value"])
        for orientation, size in (("landscape", [852, 393]), ("portrait", [393, 852])):
            result = run.call("rotate", {"orientation": orientation}, self.client.reserve())
            self.assertIs(result["dispatched"], True)
            until(lambda: run.call("look")["size"] == size)
            self.app(run, forced, dict.fromkeys(NAMES, 1))
        self.app(sibling, other, {}, sibling_traits)

        sibling.manage("renew", ticket=self.client.reserve())
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        source = self.inspect("display-access")
        del source["name"]
        target = run.manage("relaunch", args=source, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.assertIs(fresh.call("hello")["offline"], True)
        self.app(fresh, system, {}, traits)
        self.app(sibling, other, {}, sibling_traits)


if __name__ == "__main__":
    unittest.main(verbosity=2)
