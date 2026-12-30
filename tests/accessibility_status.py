"""UIKit status getters, notifications and app-rendered accessibility indicators."""
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, node, until
from visual_pairs import decode


NAMES = ("voice_over", "switch_control", "assistive_touch", "speak_screen",
         "speak_selection", "guided_access", "invert_colors", "grayscale")
DISPLAY_NAMES = {"reduce_motion", "reduce_transparency", "bold_text", "increase_contrast"}


def override(enabled):
    return {"value": "on" if enabled else "off", "enabled": enabled}


class AccessibilityStatus(EngineCase):
    def start(self, profile="iphone-17-pro"):
        args = dict(self.inspect("accessibility-status"), profile=profile, offline=True, language="en-US")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIn("accessibility_setting", hello["commands"])
        self.assertEqual(hello["fidelity"]["accessibility_setting"], "simulated")
        system = self.settings(run)
        self.assertTrue(all(item["value"] == "system" for item in system.values()))
        return run, system

    def settings(self, run):
        look = run.call("look")
        self.assertEqual(set(look["display_settings"]), DISPLAY_NAMES)
        states = look["accessibility_settings"]
        self.assertEqual(set(states), set(NAMES))
        for item in states.values():
            self.assertEqual(set(item), {"value", "enabled"})
            self.assertIs(type(item["enabled"]), bool)
            if item["value"] != "system":
                self.assertEqual(item, override(item["enabled"]))
        return states

    def change(self, run, name, value):
        ticket = run.client.reserve()
        receipt = run.call("accessibility_setting", {"name": name, "value": value}, ticket)
        self.assertEqual(set(receipt), {"dispatched", "sequence"})
        self.assertIs(receipt["dispatched"], True)
        return ticket

    def markers(self, run, tree, expected):
        # Sample all eight independent app-drawn indicators in the same frame.
        shot = run.call("shot", {"scale": 1})
        geometry = tree["geometry"]
        self.assertEqual(shot["geometry"]["revision"], geometry["revision"])
        _, rows = decode(shot["data"], geometry["width"], geometry["height"], "srgb")
        pixels = list(rows)
        for name in NAMES:
            rgb = (15, 152, 117) if expected[name]["enabled"] else (149, 161, 180)
            x, y = map(int, center(node(tree, name + "_marker")))
            actual = tuple(pixels[y][4*x:4*x+3])
            self.assertLessEqual(max(abs(a - b) for a, b in zip(actual, rgb)), 16,
                                 (name, actual, rgb))

    def app(self, run, expected, counts, pixels=False, activations=0):
        self.assertEqual(self.settings(run), expected)
        self.assertIs(run.call("settle", {"quiet_ms": 120})["stable"], True)
        tree = run.call("tree")
        self.assertFalse(tree["partial"])
        ids = [item.get("id") for item in tree["nodes"]]
        for name in NAMES:
            text = "On" if expected[name]["enabled"] else "Off"
            self.assertEqual(node(tree, name)["label"], text, name)
            self.assertEqual(node(tree, name + "_marker")["value"], text, name)
            event = node(tree, name + "_changes")
            expected_changes = counts.get(name, 0)
            self.assertEqual(event["label"], str(expected_changes), name)
            callbacks = int(node(tree, name)["value"])
            if name == "invert_colors":
                # UIKit can asynchronously repeat the current value even
                # without another request. Require every actual transition.
                self.assertGreaterEqual(callbacks, expected_changes, name)
            else:
                self.assertEqual(callbacks, expected_changes, name)
            if expected_changes:
                # The saved reading comes from inside the notification callback.
                self.assertEqual(event.get("value"), text, name)
        self.assertEqual(ids.count("voice_action"), int(expected["voice_over"]["enabled"]))
        self.assertEqual(node(tree, "activations")["label"], str(activations))
        if pixels:
            self.markers(run, tree, expected)
        return tree

    def test_only_effective_changes_notify_and_system_restores_each_status(self):
        run, system = self.start()
        display = run.call("look")["display_settings"]
        self.app(run, system, {}, pixels=True)
        current = {key: override(system[key]["enabled"]) for key in NAMES}
        for key in NAMES:
            self.change(run, key, current[key]["value"])
        self.app(run, current, {})
        counts = {}
        for key in NAMES:
            current[key] = override(not system[key]["enabled"])
            self.change(run, key, current[key]["value"])
            counts[key] = 1
            self.app(run, current, counts)
        for key in NAMES:
            self.change(run, key, current[key]["value"])
        self.app(run, current, counts, pixels=True)
        self.assertEqual(run.call("look")["display_settings"], display)
        for key in reversed(NAMES):
            self.change(run, key, "system")
            counts[key] += 1
            current[key] = system[key]
            self.app(run, current, counts)
        self.assertEqual(run.call("look")["display_settings"], display)

    def test_voice_action_visibility_and_touch_follow_voice_over_alone(self):
        run, system = self.start()
        self.change(run, "voice_over", "on")
        counts = {"voice_over": int(not system["voice_over"]["enabled"])}
        current = dict(system, voice_over=override(True))
        visible = self.app(run, current, counts)
        x, y = center(node(visible, "voice_action"))
        self.assertIs(run.tap("voice_action")["dispatched"], True)
        self.app(run, current, counts, activations=1)

        self.change(run, "voice_over", "off")
        counts["voice_over"] += 1
        current["voice_over"] = override(False)
        hidden = self.app(run, current, counts, activations=1)
        args = dict(x=x, y=y, revision=hidden["geometry"]["revision"])
        self.assertEqual(run.call("hit_test", args)["hit"], {"kind": "none"})
        self.assertIs(run.call("touch", args, self.client.reserve())["dispatched"], True)
        self.app(run, current, counts, activations=1)

        motion = run.call("look")["display_settings"]["reduce_motion"]
        value = override(not motion["enabled"])["value"]
        run.call("display_setting", dict(name="reduce_motion", value=value), self.client.reserve())
        self.assertEqual(run.call("look")["display_settings"]["reduce_motion"]["value"], value)
        self.app(run, current, counts, activations=1)

    def rejected(self, run, args, error, command="accessibility_setting"):
        ticket = run.client.reserve()
        with self.assertRaisesRegex(EngineError, "^" + error + "$"):
            run.call(command, args, ticket)
        self.assertEqual(run.client.manage("operation", ticket=ticket)["state"], "reserved")
        run.client.manage("cancel", ticket=ticket)

    def test_strict_requests_observer_denial_and_driver_replay_after_reset(self):
        owner, system = self.start()
        name = "guided_access"
        forced = override(not system[name]["enabled"])
        args = {"name": name, "value": forced["value"]}
        for fields in ({}, {"name": name}, {"value": "on"}, dict(args, name="*"),
                       dict(args, name="reduce_motion"), dict(args, name={"voice_over": None}),
                       dict(args, value=True), dict(args, value="auto"), dict(args, extra=1)):
            self.rejected(owner, fields, "invalid_request")
        self.rejected(owner, args, "invalid_request", command="display_setting")
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            owner.call("accessibility_setting", args)
        owner.disconnect()
        self.app(owner, system, {})

        def peer(role):
            grant = owner.manage("grant", args={"role": role})
            return Run(Client(CLI, grant["auth"]), owner.target, self.root)

        observer, driver = peer("observer"), peer("driver")
        try:
            self.rejected(observer, args, "denied")
            ticket = self.change(driver, name, forced["value"])
            self.app(observer, dict(system, guided_access=forced), {name: 1})
            self.change(owner, name, "system")
            driver.disconnect()
            replay = driver.call("accessibility_setting", args, ticket)
            self.assertEqual(replay["state"], "complete")
            with self.assertRaisesRegex(EngineError, "^conflict$"):
                driver.call("accessibility_setting", dict(args, value="system"), ticket)
            self.app(observer, system, {name: 2})
        finally:
            driver.disconnect()
            observer.disconnect()

    def test_mixed_overrides_rotate_in_isolation_and_end_with_generation(self):
        run, system = self.start("iphone-15-pro")
        sibling, other = self.start()
        self.app(sibling, other, {})
        current, counts = system.copy(), dict.fromkeys(NAMES, 0)
        for orientation, size in (("landscape", [852, 393]), ("portrait", [393, 852])):
            for index, key in enumerate(NAMES):
                enabled = index % 2 == int(orientation == "portrait")
                counts[key] += int(enabled != current[key]["enabled"])
                current[key] = override(enabled)
                self.change(run, key, current[key]["value"])
            result = run.call("rotate", {"orientation": orientation}, self.client.reserve())
            self.assertIs(result["dispatched"], True)
            until(lambda: run.call("look")["size"] == size)
            self.app(run, current, counts, pixels=True)
            self.app(sibling, other, {})

        sibling.manage("renew", ticket=self.client.reserve())
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        source = self.inspect("accessibility-status")
        del source["name"]
        target = run.manage("relaunch", args=source, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.assertIs(fresh.call("hello")["offline"], True)
        self.app(fresh, system, {}, pixels=True)
        self.app(sibling, other, {})


if __name__ == "__main__":
    unittest.main(verbosity=2)
