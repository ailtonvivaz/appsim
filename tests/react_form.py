"""Check native React Native input limits with a separately built, offline form."""

import json
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, Run, center, node, until
from counter import pixel


FORM = ROOT / "build/fixtures/react-form/Counter.app"
ACCESSORY = ROOT / "build/fixtures/react-form-accessory/Counter.app"


@unittest.skipUnless(FORM.is_dir(), "Build the optional React Native form fixture first")
class ReactForm(EngineCase):
    def test_native_limits_report_the_changes_accepted_by_the_app(self):
        args = dict(self.inspect("react-form"), offline=True, language="en-US", history=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        owner = self.track(target).ready()
        grant = owner.manage("grant", args={"role": "driver"})
        driver = Run(Client(CLI, grant["auth"]), owner.target, self.root)
        try:
            self.exercise(owner, driver)
        finally:
            driver.disconnect()

    def exercise(self, owner, driver):
        hello = driver.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIs(hello["can_drive"], True)
        self.assertIn("fill", hello["commands"])
        oversized, typed = "85491276", "76214395"
        markers = (oversized, typed, oversized[:4], typed[:4])

        def read():
            nodes = owner.call("tree")["nodes"]
            # Check text fields independently of numeric geometry and IDs.
            for item in nodes:
                for field in ("label", "value"):
                    self.assertFalse(any(m in item.get(field, "") for m in markers),
                                     "private text in an accessibility observation")
            by_id = {n["id"]: n for n in nodes if "id" in n}
            if "code" in by_id:
                self.assertIs(by_id["code"].get("secure"), True)
                self.assertFalse("value" in by_id["code"], "secure value exposed")
            if "code-length" in by_id:
                self.assertLessEqual(int(by_id["code-length"]["label"]), 4)
            return by_id

        def expect(name, value):
            until(lambda: read().get(name, {}).get("label") == value)

        def tap(name):
            self.assertIs(driver.tap(name)["dispatched"], True)

        def edit(command, **fields):
            ticket = driver.client.reserve()
            revision = driver.call("tree")["geometry"]["revision"]
            result = driver.call(command, dict(fields, revision=revision), ticket)
            self.assertEqual(set(result), {"sequence", "dispatched"})
            self.assertIs(result["dispatched"], True)
            return ticket

        until(lambda: {"code", "amount", "notes", "code-length"} <= read().keys(), timeout=12)
        expect("code-length", "2")
        tap("code")
        until(lambda: "appsim.keyboard.1" in read())
        self.assertNotIn("appsim.keyboard.decimal", read())
        filled = edit("fill", text=oversized)
        expect("code-length", "4")
        edit("fill", text="")
        expect("code-length", "0")
        entered = edit("type", text=typed)
        expect("code-length", "4")
        tap("appsim.keyboard.9")
        edit("key", key="select_all")
        expect("code-length", "4")
        edit("type", text="36")
        expect("code-length", "2")
        reports = [owner.manage("history"), owner.manage("status")]
        for ticket in (filled, entered):
            receipt = driver.client.manage("operation", ticket=ticket)
            self.assertEqual(receipt["state"], "complete")
            reports.append(receipt)
        encoded = json.dumps(reports)
        self.assertFalse(any(json.dumps(m) in encoded for m in markers), "private text in receipts")

        # A public field confirms which prefix survived and that replacing
        # the selection uses its entire allowance, even when the field was full.
        tap("amount")
        until(lambda: "appsim.keyboard.decimal" in read())
        edit("fill", text="3.14159")
        expect("amount-result", "3.14")
        edit("key", key="select_all")
        edit("type", text="2")
        tap("appsim.keyboard.decimal")
        tap("appsim.keyboard.5")
        expect("amount-result", "2.5")

        # The sixth UTF-16 unit would split the last emoji. Native maxLength
        # must stop at the preceding character boundary and preserve the LF.
        tap("notes")
        edit("fill", text="go\n📦💡")
        expect("notes-result", "go↵📦")


@unittest.skipUnless(ACCESSORY.is_dir(), "Build the optional React Native accessory variant first")
class ReactFormAccessory(EngineCase):
    def start_form(self):
        args = dict(self.inspect("react-form-accessory"), offline=True, language="en-US")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        ui = self.track(target).ready()
        self.assertIs(ui.call("hello")["offline"], True)
        required = {"code", "amount", "notes", "done-count", "submit-count"}
        until(lambda: required <= {n.get("id") for n in ui.call("tree")["nodes"]}, timeout=12)
        return ui

    def test_code_toolbar_tracks_focus_and_dismisses_once_per_press(self):
        ui = self.start_form()

        def tap(identifier):
            self.assertIs(ui.tap(identifier)["dispatched"], True)

        def matches(count, keyboard, custom):
            tree = ui.call("tree")
            buttons = [n for n in tree["nodes"] if n.get("id") == "code-done"]
            self.assertLessEqual(len(buttons), 1, "duplicate accessory button")
            if tree["partial"] or bool(buttons) != custom:
                return False
            self.assertEqual(node(tree, "submit-count")["label"], "Submitted 0")
            if not any(n.get("id") == "done-count" and n.get("label") == f"Done {count}"
                       for n in tree["nodes"]):
                return False
            if buttons:
                button = buttons[0]
                self.assertEqual((button["role"], button["label"]), ("button", "Done"))
                if any(button.get(flag) for flag in ("offscreen", "covered", "disabled")):
                    return False
            return ui.call("look")["keyboardUp"] is keyboard

        def painted():
            # Sample blank padding inside the app's button, independent of
            # the keyboard's theme, labels, layout or number of controls.
            x, y, width, height = node(ui.call("tree"), "code-done")["frame"]
            self.assertAlmostEqual(height, 44, delta=1)
            self.assertGreater(width, 20)
            image = ui.call("shot", {"scale": 1})
            color = pixel(image["data"], int(x + 8), int(y + height / 2))
            return all(abs(a - b) <= 5 for a, b in zip(color, (23, 92, 105)))

        until(lambda: matches(0, False, False), timeout=12)
        for field, value in (("amount", "2.50"), ("notes", "Ready")):
            tap("code")
            until(lambda: matches(0, True, True))
            until(painted)
            # Switch directly. The app's custom button must leave the screen.
            tap(field)
            until(lambda: matches(0, True, False))
            revision = ui.call("tree")["geometry"]["revision"]
            reply = ui.call("fill", dict(text=value, revision=revision), self.client.reserve())
            self.assertIs(reply["dispatched"], True)
            until(lambda: node(ui.call("tree"), field + "-result")["label"] == value)
            self.assertTrue(matches(0, True, False))

        for count in (1, 2):
            tap("code")
            until(lambda: matches(count - 1, True, True))
            tap("code-done")
            until(lambda: matches(count, False, False))
            self.assertTrue(ui.call("settle", {"quiet_ms": 250})["stable"])
            self.assertTrue(matches(count, False, False))

    def test_decimal_toolbar_confirm_submits_once_and_dismisses(self):
        ui = self.start_form()

        def confirmations(tree):
            return [n for n in tree["nodes"] if n.get("label") == "Confirm" and n["role"] == "button"]

        def ready():
            tree = ui.call("tree")
            buttons = confirmations(tree)
            return (not tree["partial"] and len(buttons) == 1
                    and not any(n.get("id") == "code-done" for n in tree["nodes"])
                    and not any(buttons[0].get(flag) for flag in ("offscreen", "covered", "disabled")))

        self.assertIs(ui.tap("code")["dispatched"], True)
        until(lambda: any(n.get("id") == "code-done" for n in ui.call("tree")["nodes"]))
        self.assertFalse(confirmations(ui.call("tree")))
        self.assertIs(ui.tap("amount")["dispatched"], True)
        until(ready)
        revision = ui.call("tree")["geometry"]["revision"]
        result = ui.call("fill", dict(text="6.25", revision=revision), self.client.reserve())
        self.assertIs(result["dispatched"], True)
        until(lambda: node(ui.call("tree"), "amount-result")["label"] == "6.25")

        # The app supplies a title for the standard button, but no test ID.
        # Dispatch at the center from the same observation as the revision.
        tree = ui.call("tree")
        self.assertEqual(node(tree, "submit-count")["label"], "Submitted 0")
        button, = confirmations(tree)
        x, y = center(button)
        args = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        self.assertIs(ui.call("touch", args, self.client.reserve())["dispatched"], True)
        until(lambda: not ui.call("look")["keyboardUp"])
        until(lambda: node(ui.call("tree"), "submit-count")["label"] == "Submitted 1")
        self.assertTrue(ui.call("settle", {"quiet_ms": 250})["stable"])
        result = ui.call("tree")
        self.assertFalse(confirmations(result))
        self.assertFalse(any(n.get("id") == "code-done" for n in result["nodes"]))
        self.assertEqual(node(result, "amount-result")["label"], "6.25")
        self.assertEqual(node(result, "submit-count")["label"], "Submitted 1")
        self.assertEqual(node(result, "done-count")["label"], "Done 0")


if __name__ == "__main__":
    unittest.main(verbosity=2)
