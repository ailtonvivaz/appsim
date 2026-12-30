"""Check phone controls through the state their SwiftUI form actually receives."""
from datetime import datetime, timezone
import json
import unittest

from lifecycle import EngineCase, center, node, until


class ValueControls(EngineCase):
    def settled(self, quiet=200):
        self.assertTrue(self.app.call("settle", {"quiet_ms": quiet})["stable"])
        tree = self.app.call("tree")
        self.assertFalse(tree["partial"])
        return tree

    def open_page(self, page, profile="iphone-17-pro"):
        args = dict(self.inspect("value-controls"), profile=profile, language="en-US",
                    offline=True, history=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.app = self.track(target).ready()
        key = "go." + page
        until(lambda: any(n.get("id") == key for n in self.app.call("tree")["nodes"]))
        # Enter once. A process exit during construction must fail this test.
        self.touch(self.settled(), key)
        return self.settled(300)

    def send(self, tree, command, **args):
        args["revision"] = tree["geometry"]["revision"]
        result = self.app.call(command, args, self.client.reserve())
        self.assertTrue(result["dispatched"])

    def touch(self, tree, target):
        if isinstance(target, str):
            target = node(tree, target)
        x, y = center(target)
        self.send(tree, "touch", x=x, y=y)

    def one(self, tree, **fields):
        matches = [n for n in tree["nodes"] if all(n.get(k) == v for k, v in fields.items())]
        self.assertEqual(len(matches), 1, fields)
        return matches[0]

    def channel(self, tree, name):
        self.assertEqual(node(tree, "channel")["label"], name)
        selected = [n.get("label") for n in tree["nodes"] if n["role"] == "button"
                    and n.get("label") in ("Bass", "Keys", "Drums") and n.get("selected")]
        self.assertEqual(selected, [name])
        return self.one(tree, role="slider", value=name)

    def adjust(self, tree, target, direction):
        self.assertEqual(target["role"], "slider")
        x, y = center(target)
        self.send(tree, "adjust", x=x, y=y, target=target["adjustment"], direction=direction)
        return self.settled(400)

    def test_slider_adjusts_the_bound_gain(self):
        tree = self.open_page("levels")
        for direction, gain in (("increment", 66), ("decrement", 65)):
            tree = self.adjust(tree, node(tree, "gain"), direction)
            self.assertEqual(node(tree, "gain")["value"], f"{gain}%")
            self.assertEqual(node(tree, "mix")["label"], f"Off {gain}")

    def test_adjust_wheel_updates_segment_and_binding(self):
        tree = self.open_page("choice")
        wheel = self.channel(tree, "Keys")
        for direction, expected in (("increment", "Drums"), ("decrement", "Keys")):
            tree = self.adjust(tree, wheel, direction)
            wheel = self.channel(tree, expected)

    def test_adjust_one_day_wheel_and_restore_the_original_instant(self):
        tree = self.open_page("dial")

        def instant(snapshot):
            return datetime.fromisoformat(node(snapshot, "session")["label"].replace("Z", "+00:00"))

        def day(snapshot):
            # The weekday column is wider than the hour, minute and period.
            return max((n for n in snapshot["nodes"] if n["role"] == "slider"),
                       key=lambda n: n["frame"][2])

        first = instant(tree)
        later = self.adjust(tree, day(tree), "increment")
        self.assertNotEqual(day(tree)["value"], day(later)["value"])
        # A day on the local calendar can include a clock change.
        self.assertLessEqual(abs((instant(later) - first).total_seconds() - 86400), 3600)
        restored = self.adjust(later, day(later), "decrement")
        self.assertEqual(instant(restored), first)
        self.assertEqual(day(restored)["value"], day(tree)["value"])

    def test_stepper_changes_and_stops_at_both_limits(self):
        tree = self.open_page("units")
        self.assertEqual(node(tree, "tracks")["label"], "3")
        # Both subcontrols expose the current count, including at each limit.
        # Use their own hit regions instead of guessing half of a combined row.
        for increment, expected in ((False, (2, 1, 1)), (True, (*range(2, 17), 16)), (False, (15,))):
            for count in expected:
                identifier = "units-Increment" if increment else "units-Decrement"
                control = self.one(tree, id=identifier, role="button")
                self.assertEqual(control["value"], node(tree, "tracks")["label"])
                self.touch(tree, control)
                tree = self.settled(100)
                self.assertEqual(node(tree, "tracks")["label"], str(count))

    def test_tabs_stay_on_screen_and_preserve_the_count(self):
        for profile in ("iphone-15-pro", "iphone-17-pro"):
            with self.subTest(profile=profile):
                tree = self.open_page("units", profile)
                self.touch(tree, "units-Increment")
                for label in ("Session", "Studio"):
                    tree = self.settled(300)
                    geometry = tree["geometry"]
                    self.assertEqual(geometry["visual"]["idiom"], "phone")
                    button = self.one(tree, role="button", label=label)
                    x, y = center(button)
                    self.assertTrue(0 < x < geometry["width"], button)
                    self.assertTrue(geometry["height"] - 96 < y < geometry["height"], button)
                    self.assertFalse(button.get("covered") or button.get("offscreen"))
                    self.touch(tree, button)
                    if label == "Session":
                        self.assertEqual(node(self.settled(300), "session.title")["label"], "New session")
                self.assertEqual(node(self.settled(300), "tracks")["label"], "4")

    def test_segment_and_wheel_update_each_other(self):
        tree = self.open_page("choice")
        self.channel(tree, "Keys")
        self.touch(tree, self.one(tree, role="button", label="Drums"))
        tree = self.settled(350)
        wheel = self.channel(tree, "Drums")
        x, y = center(wheel)
        distance = wheel["frame"][3] / 4
        self.send(tree, "swipe", x=x, y=y - distance, to_x=x, to_y=y + distance, ms=440)
        # UIKit publishes a wheel row before SwiftUI commits its binding.
        # A quiet tree during deceleration is insufficient evidence of either.
        until(lambda: node(self.app.call("tree"), "channel")["label"] != "Drums")
        changed = self.settled(450)
        # Deceleration may stop on either earlier row. All representations
        # must agree on the final selection.
        selected = node(changed, "channel")["label"]
        self.assertIn(selected, ("Keys", "Bass"))
        self.channel(changed, selected)

    def test_editor_actions_and_private_input(self):
        tree = self.open_page("editor")
        self.assertEqual(node(tree, "transport")["label"], "Idle")
        for key, state in (("arm", "Armed"), ("play", "Playing"), ("stop", "Stopped")):
            self.touch(tree, key)
            tree = self.settled()
            self.assertEqual(node(tree, "transport")["label"], state, key)

        marker = "cue782q"
        self.assertEqual(node(tree, "lengths")["label"], "0 / 0")
        self.touch(tree, "room")
        until(lambda: self.app.call("look")["keyboardUp"])
        self.send(self.settled(), "type", text="oak")
        tree = self.settled()
        self.assertEqual(node(tree, "lengths")["label"], "3 / 0")
        self.touch(tree, "cue")
        self.send(self.settled(), "type", text=marker)
        updated = self.settled()
        self.assertEqual(node(updated, "lengths")["label"], f"3 / {len(marker)}")
        for snapshot in (tree, updated):
            field = node(snapshot, "cue")
            self.assertIs(field.get("secure"), True)
            self.assertFalse("value" in field, "secure value exposed")
        observations = [updated, self.app.call("tree", {"containers": True}), self.app.manage("history")]
        self.assertFalse(marker in json.dumps(observations), "secure input echoed")

    def test_calendar_changes_the_bound_date_wheel(self):
        tree = self.open_page("dates")
        # The fixed instant can fall on different local days. Use a visible
        # weekday well away from it and read the other control's selection.
        day = self.one(tree, role="button", label="Monday, February 4")
        self.touch(tree, day)
        updated = self.settled(350)
        self.one(updated, role="slider", value="Mon, Feb 4")
        if not any(n.get("id") == "session" for n in updated["nodes"]):
            # Reveal the readout below the calendar from the form's gutter.
            x, h = updated["geometry"]["width"] - 12, updated["geometry"]["height"]
            self.send(updated, "swipe", x=x, y=h * .75, to_x=x, to_y=h * .45, ms=450)
            updated = self.settled(350)
        value = node(updated, "session")["label"]
        stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
        # The wire readout uses UTC. Local midnight need not be UTC midnight.
        expected = datetime(2030, 2, 4, tzinfo=timezone.utc).date()
        self.assertLessEqual(abs((stamp.date() - expected).days), 1)

    def test_combined_form_opens(self):
        tree = self.open_page("all")
        self.assertEqual(node(tree, "mix")["label"], "Off 65")
        self.assertEqual(node(tree, "tracks")["label"], "3")
        self.channel(tree, "Keys")


if __name__ == "__main__":
    unittest.main(verbosity=2)
