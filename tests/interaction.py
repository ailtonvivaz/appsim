"""Exercise the public input commands against an independent UIKit screen."""
from contextlib import closing
import json
import sqlite3
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, exchange, node, until
from counter import pixel


class Interaction(EngineCase):
    def setUp(self):
        super().setUp()
        args = dict(self.inspect("input"), history=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.run_ui = self.track(target).ready()
        self.tree = self.run_ui.call("tree")
        self.revision = self.tree["geometry"]["revision"]

    def send(self, command, **args):
        return self.run_ui.call(command, dict(revision=self.revision, **args), self.client.reserve())

    def label(self, identifier):
        return node(self.run_ui.call("tree"), identifier)["label"]

    def assert_eventually(self, identifier, expected):
        until(lambda: self.label(identifier) == expected, timeout=3)

    def test_composed_text_and_deletion_only_execute_once(self):
        run = self.run_ui
        self.assertTrue(run.tap("plain")["dispatched"])
        too_short = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^deadline$"):
            exchange(run.proc, 2, self.client.auth, "type", run.target,
                     dict(text="x"*300, revision=self.revision), too_short, timeout_ms=400)
        self.assertEqual(self.client.manage("operation", ticket=too_short)["state"], "rejected")
        self.assertEqual(self.label("mirror"), "empty")
        text = "Café 👩🏽‍💻"
        args = dict(text=text, revision=self.revision)
        ticket = self.client.reserve()
        self.assertTrue(run.call("type", args, ticket)["dispatched"])
        self.assert_eventually("mirror", text)
        run.disconnect()
        self.assertEqual(run.call("type", args, ticket)["state"], "complete")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            run.call("type", dict(args, text="different"), ticket)
        self.assertEqual(self.label("mirror"), text)
        self.assertTrue(self.send("type", text="\bZ")["dispatched"])
        self.assert_eventually("mirror", "Café Z")

    def test_focus_handoff_stops_typing_and_secure_values_stay_private(self):
        run = self.run_ui
        self.assertTrue(run.tap("plain")["dispatched"])
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
            run.call("type", dict(text="!must-not-cross-fields", revision=self.revision), ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "unknown")
        self.assertEqual(self.label("mirror"), "!")
        self.assertEqual(self.label("length"), "0")
        marker = "synthetic-password-42"
        second = self.client.reserve()
        self.assertTrue(run.call("type", dict(text=marker, revision=self.revision), second)["dispatched"])
        self.assert_eventually("length", str(len(marker)))
        tree = run.call("tree")
        self.assertTrue(node(tree, "secret")["secure"])
        self.assertNotIn("value", node(tree, "secret"))
        responses = json.dumps([tree, run.manage("history"), run.manage("status"),
                                self.client.manage("operation", ticket=second)])
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            persisted = "\n".join(db.iterdump())
        for canary in (marker, "must-not-cross-fields"):
            self.assertFalse(canary in responses or canary in persisted, "input leaked")

    def test_gesture_delivery_swipe_hold_and_scroll(self):
        run = self.run_ui
        x, y = center(node(self.tree, "pad"))
        swipe = dict(x=x-95, y=y, to_x=x+95, to_y=y, ms=260, revision=self.revision)
        ticket = self.client.reserve()
        self.assertTrue(run.call("swipe", swipe, ticket)["dispatched"])
        self.assert_eventually("motion", "swipes 1 holds 0")
        self.assertEqual(run.call("swipe", swipe, ticket)["state"], "complete")
        self.assertTrue(self.send("long_press", x=x, y=y, ms=600)["dispatched"])
        self.assert_eventually("motion", "swipes 1 holds 1")
        x, y = center(node(self.tree, "scroll"))
        self.assertEqual(self.label("scroll-state"), "top")
        self.assertTrue(self.send("swipe", x=x, y=y+85, to_x=x, to_y=y-85, ms=350)["dispatched"])
        self.assert_eventually("scroll-state", "scrolled")

    def test_double_tap_and_simultaneous_taps_execute_once(self):
        run = self.run_ui
        x, y = center(node(self.tree, "gestures"))
        args = dict(x=x, y=y, revision=self.revision)
        ticket = self.client.reserve()
        self.assertTrue(run.call("double_tap", args, ticket)["dispatched"])
        self.assert_eventually("gestures", "double 1")
        self.assertEqual(run.call("double_tap", args, ticket)["state"], "complete")
        for count in range(2, 6):
            with self.subTest(contacts=count):
                xs = [x + (i - (count - 1) / 2) * 52 for i in range(count)]
                points = [dict(x=p, y=y, to_x=p, to_y=y) for p in xs]
                args = dict(points=points, ms=60, revision=self.revision)
                ticket = self.client.reserve()
                self.assertTrue(run.call("multi_touch", args, ticket)["dispatched"])
                self.assert_eventually("gestures", f"tap-{count} {count}")
                self.assertEqual(run.call("multi_touch", args, ticket)["state"], "complete")
                self.assertEqual(self.label("gestures"), f"tap-{count} {count}")

    def test_two_finger_pinch_pan_and_rotation_reach_recognizers(self):
        x, y = center(node(self.tree, "gestures"))

        def path(dx, dy, target_dx, target_dy):
            return dict(x=x+dx, y=y+dy, to_x=x+target_dx, to_y=y+target_dy)

        for expected, points in (
            ("expand 1", [path(-36, 0, -105, 0), path(36, 0, 105, 0)]),
            ("shrink 2", [path(-105, 0, -36, 0), path(105, 0, 36, 0)]),
            ("pan 3", [path(-100, -24, 85, -24), path(-100, 24, 85, 24)]),
            ("rotate 4", [path(-54, 0, -42, -34), path(54, 0, 42, 34)]),
        ):
            with self.subTest(gesture=expected):
                self.assertTrue(self.send("multi_touch", points=points, ms=300)["dispatched"])
                self.assert_eventually("gestures", expected)

    def test_entire_gesture_is_checked_before_any_contact(self):
        run = self.run_ui
        x, y = center(node(self.tree, "delayed"))
        point = dict(x=x, y=y, to_x=x, to_y=y)
        pair = [point, dict(point, x=x+50, to_x=x+50)]
        for points, ms in (([point], 60), (pair * 3, 60), (pair, 49), (pair, 4001),
                           (pair, 60.5), ([point, dict(x=x, y=y)], 60),
                           ([point, dict(point, extra=1)], 60), ([point, dict(point, y=True)], 60)):
            with self.subTest(points=points, ms=ms), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.send("multi_touch", points=points, ms=ms)
        for command, args in (("double_tap", dict(x=x, y=y)),
                              ("multi_touch", dict(points=pair, ms=60))):
            with self.subTest(command=command), self.assertRaisesRegex(EngineError, "^stale_geometry$"):
                run.call(command, dict(args, revision=self.revision+1), self.client.reserve())
        with self.assertRaisesRegex(EngineError, "^outside_surface$"):
            self.send("multi_touch", points=[point, dict(point, to_x=self.tree["geometry"]["width"]+1)], ms=60)
        with self.assertRaisesRegex(EngineError, "^deadline$"):
            exchange(run.proc, 2, self.client.auth, "double_tap", run.target,
                     dict(x=x, y=y, revision=self.revision), self.client.reserve(), timeout_ms=140)
        self.assertEqual(self.label("delayed"), "idle")

    def test_reject_unfocused_input_stale_geometry_and_bad_arguments(self):
        run = self.run_ui
        x, y = center(node(self.tree, "pad"))
        point = dict(x=x, y=y, ms=180)
        swipe = dict(point, to_x=x+95, to_y=y)
        with self.assertRaisesRegex(EngineError, "^no_focus$"):
            self.send("type", text="a")
        for cmd, args in (("type", dict(text="a")), ("long_press", point), ("swipe", swipe)):
            with self.subTest(command=cmd), self.assertRaisesRegex(EngineError, "^stale_geometry$"):
                run.call(cmd, dict(args, revision=self.revision+1), self.client.reserve())
        with self.assertRaisesRegex(EngineError, "^outside_surface$"):
            self.send("swipe", **dict(swipe, to_x=self.tree["geometry"]["width"] + 1))
        for cmd, args in (("type", dict(text="")), ("type", dict(text="é"*257)),
                          ("swipe", dict(swipe, ms=49)), ("long_press", dict(point, ms=4001)),
                          ("type", dict(text="x", extra=1))):
            with self.subTest(command=cmd), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.send(cmd, **args)
        role = run.manage("grant", args={"role":"observer"})
        viewer = Run(Client(CLI, role["auth"]), run.target, self.root)
        try:
            for cmd, args in (("type", dict(text="a")), ("long_press", point), ("swipe", swipe)):
                with self.subTest(command=cmd), self.assertRaisesRegex(EngineError, "^denied$"):
                    viewer.call(cmd, dict(args, revision=self.revision), viewer.client.reserve())
        finally:
            viewer.disconnect()
        self.assertEqual(self.label("motion"), "swipes 0 holds 0")
        self.assertEqual(self.label("mirror"), "empty")

    def test_expired_contact_is_canceled_instead_of_lifted(self):
        run = self.run_ui
        x, y = center(node(self.tree, "delayed"))
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
            exchange(run.proc, 2, self.client.auth, "long_press", run.target,
                     dict(x=x, y=y, ms=100, revision=self.revision), ticket, timeout_ms=300)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "unknown")
        self.assert_canceled("canceled")
        self.assertEqual(self.label("motion"), "swipes 0 holds 0")

    def test_expired_multi_touch_cancels_all_contacts_together(self):
        run = self.run_ui
        x, y = center(node(self.tree, "delayed"))
        ticket = self.client.reserve()
        points = [dict(x=x+offset, y=y, to_x=x+offset+20, to_y=y) for offset in (-50, 50)]
        with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
            exchange(run.proc, 2, self.client.auth, "multi_touch", run.target,
                     dict(points=points, ms=100, revision=self.revision), ticket, timeout_ms=300)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "unknown")
        self.assert_canceled("canceled 2")

    def assert_canceled(self, expected):
        def recovered():
            try:
                return self.label("delayed") == expected
            except EngineError as error:
                if str(error) != "ui_stalled":
                    raise
                return False

        until(recovered, timeout=3)

    def keyboard(self, *keys):
        for name in keys:
            with self.subTest(key=name):
                self.assertTrue(self.run_ui.tap("appsim.keyboard." + name)["dispatched"])

    def test_touch_keyboard_pages_shift_return_and_dismissal(self):
        run = self.run_ui
        self.assertTrue(run.tap("plain")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        self.keyboard("shift", "a", "b", "space", "numbers", "7", "at")
        self.assert_eventually("mirror", "Ab 7@")
        self.keyboard("delete", "symbols", "#", "letters", "c", "return")
        self.assert_eventually("mirror", "Ab 7#c")
        self.keyboard("dismiss")
        until(lambda: not run.call("look")["keyboardUp"], timeout=3)
        self.assertFalse(any(n.get("id", "").startswith("appsim.keyboard.")
                             for n in run.call("tree")["nodes"]))
        with self.assertRaisesRegex(EngineError, "^no_focus$"):
            self.send("type", text="z")

    def test_touch_keyboard_retargets_when_insertion_moves_focus(self):
        run = self.run_ui
        self.assertTrue(run.tap("plain")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        # The fixture moves to the secure field while handling the exclamation.
        self.keyboard("numbers", "!")
        self.assert_eventually("mirror", "!")
        self.assertEqual(self.label("length"), "0")
        self.keyboard("a", "b", "delete")
        self.assert_eventually("length", "1")
        self.assertEqual(self.label("mirror"), "!")
        self.assertNotIn("value", node(run.call("tree"), "secret"))

    def test_touch_keyboard_follows_decimal_and_email_traits(self):
        run = self.run_ui
        self.assertTrue(run.tap("decimal")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        separator = self.label("appsim.keyboard.decimal")
        self.keyboard("1", "decimal", "3", "delete", "5")
        self.assert_eventually("mirror", "1" + separator + "5")
        self.assertTrue(run.tap("email")["dispatched"])
        self.keyboard("a", "at", "b", "period", "c")
        self.assert_eventually("mirror", "a@b.c")
        self.keyboard("return")
        self.assert_eventually("mirror", "submitted")
        until(lambda: not run.call("look")["keyboardUp"], timeout=3)

    def test_brazilian_keyboard_labels_and_decimal_are_instance_local(self):
        args = dict(self.inspect("input"), language="pt-BR")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        brazil = self.track(target).ready()
        for run, separator, space, enter in ((brazil, ",", "espaço", "retorno"),
                                             (self.run_ui, ".", "space", "return")):
            self.assertTrue(run.tap("decimal")["dispatched"])
            until(lambda: run.call("look")["keyboardUp"], timeout=3)
            self.assertEqual(node(run.call("tree"), "appsim.keyboard.decimal")["label"], separator)
            for key in ("1", "decimal", "5"):
                self.assertTrue(run.tap("appsim.keyboard." + key)["dispatched"])
            until(lambda: node(run.call("tree"), "mirror")["label"] == "1" + separator + "5", timeout=3)
            self.assertTrue(run.tap("plain")["dispatched"])
            tree = run.call("tree")
            self.assertEqual(node(tree, "appsim.keyboard.space")["label"], space)
            self.assertEqual(node(tree, "appsim.keyboard.return")["label"], enter)
        tree = brazil.call("tree")
        self.assertEqual(node(tree, "appsim.keyboard.delete")["label"], "apagar")
        self.assertEqual(node(tree, "appsim.keyboard.dismiss")["label"], "ocultar teclado")

    def test_touch_keyboard_recolors_and_rotates_with_the_window(self):
        run = self.run_ui
        self.assertTrue(run.tap("plain")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        x, y, width, height = node(run.call("tree"), "appsim.keyboard.space")["frame"]
        self.assertGreater(width, 150)
        self.assertGreater(height, 40)

        def brightness():
            # Sample the cap away from its label, shadow and rounded corners.
            png = run.call("shot", {"scale": 1})["data"]
            return sum(pixel(png, int(x + 20), int(y + height / 2))) / 3

        run.call("appearance", {"value": "light"}, self.client.reserve())
        until(lambda: brightness() > 235, timeout=4)
        run.call("appearance", {"value": "dark"}, self.client.reserve())
        until(lambda: brightness() < 130, timeout=4)
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("tree")["geometry"]["width"] == self.tree["geometry"]["height"])
        tree = run.call("tree")
        for key in ("q", "p", "shift", "return", "dismiss"):
            item = node(tree, "appsim.keyboard." + key)
            self.assertEqual(item["role"], "button")
            self.assertFalse(item.get("covered") or item.get("offscreen"))
            x, y, width, height = item["frame"]
            self.assertGreaterEqual(x, 0)
            self.assertGreaterEqual(y, 0)
            self.assertLessEqual(x + width, tree["geometry"]["width"])
            self.assertLessEqual(y + height, tree["geometry"]["height"])
        self.keyboard("q", "p")
        self.assert_eventually("mirror", "qp")

    def test_keyboard_reports_current_occlusion_after_rotation_and_dismissal(self):
        run = self.run_ui

        def check(phase, frame, up):
            look = run.call("look")
            with self.subTest(phase=phase):
                self.assertEqual(look["keyboardUp"], up)
                self.assertEqual(look["keyboardFrame"], frame, f"window={look['size']}")

        empty = "{{0, 0}, {0, 0}}"
        check("initial", empty, False)
        self.assertTrue(run.tap("plain")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        check("portrait", "{{0, 538}, {402, 336}}", True)
        shown = run.call("look")["keyboardShown"]
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("look")["size"] == [874, 402])
        check("landscape", "{{0, 193}, {874, 209}}", True)
        self.assertEqual(run.call("look")["keyboardShown"], shown)
        self.keyboard("dismiss")
        until(lambda: not run.call("look")["keyboardUp"], timeout=3)
        check("hidden", empty, False)
        run.call("rotate", {"orientation": "portrait"}, self.client.reserve())
        until(lambda: run.call("look")["size"] == [402, 874])
        check("rotated while hidden", empty, False)

    def test_first_resized_tree_has_current_keys_on_both_profiles(self):
        args = dict(self.inspect("input"), profile="iphone-15-pro", offline=True)
        small = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        for run, width, height in ((self.run_ui, 402, 874), (small, 393, 852)):
            self.assertTrue(run.tap("plain")["dispatched"])
            until(lambda: run.call("look")["keyboardUp"])
            for index in range(8):
                portrait = index % 2 == 1
                w, h, panel = (width, height, 336) if portrait else (height, width, 209)
                orientation = "portrait" if portrait else "landscape"
                self.assertTrue(run.call("rotate", {"orientation": orientation},
                                         self.client.reserve())["dispatched"])

                def resized():
                    tree = run.call("tree")
                    if (tree["geometry"]["width"], tree["geometry"]["height"]) != (w, h):
                        return False
                    # Do not retry once the engine has published the new bounds.
                    for key in ("q", "p", "space", "return", "dismiss"):
                        item = node(tree, "appsim.keyboard." + key)
                        x, y, size_x, size_y = item["frame"]
                        detail = (w, h, index, key, item["frame"])
                        self.assertFalse(item.get("covered") or item.get("offscreen"), detail)
                        self.assertTrue(0 <= x < x + size_x <= w, detail)
                        safe_bottom = 34 if portrait else 21
                        self.assertTrue(h - panel <= y < y + size_y <= h - safe_bottom, detail)
                        if not portrait:
                            side = 62 if width == 402 else 59
                            self.assertTrue(side <= x and x + size_x <= w - side, detail)
                        if key == "dismiss":
                            self.assertGreaterEqual(min(size_x, size_y), 44, detail)
                    return True

                until(resized, timeout=3)
            self.assertTrue(run.tap("appsim.keyboard.q")["dispatched"])
            until(lambda: node(run.call("tree"), "mirror")["label"] == "q")
            self.assertTrue(run.tap("appsim.keyboard.dismiss")["dispatched"])
            until(lambda: not run.call("look")["keyboardUp"])

    def test_keyboard_layout_guide_and_notifications_follow_rotation(self):
        run = self.run_ui

        def settled():
            # Let the simulated show or hide animation finish before counting
            # notifications or rotating an already visible keyboard.
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            probe = node(run.call("tree"), "keyboard-guide")
            value = json.loads(probe["value"])
            value["bottom"] = probe["frame"][1] + probe["frame"][3]
            return value

        initial = settled()
        self.assertTrue(run.tap("plain")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        portrait = settled()
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("look")["size"] == [874, 402])
        landscape = settled()
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        unchanged = settled()
        self.keyboard("dismiss")
        until(lambda: not run.call("look")["keyboardUp"], timeout=3)
        hidden = settled()
        run.call("rotate", {"orientation": "portrait"}, self.client.reserve())
        until(lambda: run.call("look")["size"] == [402, 874])
        returned = settled()

        # The hidden guide reserves the safe area. Its width must follow the
        # profile from first presentation, even before the first keystroke.
        for name, observed, guide, counts in [
            ("initial", initial, [0, 840, 402, 34], [0, 0, 0, 0]),
            ("portrait", portrait, [0, 538, 402, 336], [1, 1, 1, 0]),
            ("landscape", landscape, [0, 193, 874, 209], [2, 2, 1, 0]),
            ("hidden", hidden, [0, 381, 874, 21], [3, 3, 1, 1]),
            ("returned", returned, [0, 840, 402, 34], [3, 3, 1, 1]),
        ]:
            with self.subTest(phase=name, observed=observed):
                self.assertEqual(observed["guide"], guide)
                self.assertEqual(observed["bottom"], guide[1])
                self.assertEqual(observed["counts"], counts)
        self.assertEqual(portrait["did"], portrait["guide"])
        self.assertEqual(landscape["begin"], portrait["did"])
        self.assertEqual(landscape["will"], [0, 193, 874, 209])
        self.assertEqual(landscape["did"], landscape["will"])
        self.assertEqual(unchanged, landscape)
        self.assertEqual(hidden["begin"], landscape["did"])
        self.assertEqual(hidden["will"], [0, 402, 874, 209])
        self.assertEqual(hidden["did"], hidden["will"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
