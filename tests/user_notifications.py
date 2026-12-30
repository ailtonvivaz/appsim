"""Offline foreground notifications and default actions in one app process."""
import json
import secrets
import time
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


COMMANDS = {"user_notifications", "deliver_notification", "respond_notification"}


def payload(mode="show", **data):
    return dict(title="Order", body="Ready", data=dict(route="orders/42", mode=mode, **data))


class UserNotifications(EngineCase):
    def start(self, enabled=True, previous=None):
        args = dict(self.inspect("user-notifications"), offline=True)
        if enabled:
            args["synthetic_notifications"] = True
        if previous is None:
            target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        else:
            previous.disconnect()
            previous.manage("stop")
            self.client.wait(previous.target, lambda s: s["stage"] == "exited")
            until(previous.observer.gone)
            del args["name"]
            target = previous.manage("relaunch", args=args, ticket=self.client.reserve())
            self.runs.remove(previous)
        run = self.track(target).ready()
        if previous is not None:
            self.assertEqual(previous.target["instance"], run.target["instance"])
            self.assertNotEqual(previous.target["generation"], run.target["generation"])
        self.verify_ui(run, "0 / 0", "Ready" if enabled else "Unavailable")
        return run

    def observe(self, run, delivery, state, authorized=True, delegate=True):
        status = run.call("user_notifications")
        self.assertGreater(status.pop("sequence"), 0)
        self.assertEqual(status, dict(authorized=authorized, can_present=delegate, can_respond=delegate,
                                      delivery=delivery, state=state))

    def verify_ui(self, run, counts, detail):
        tree = run.call("tree")
        self.assertEqual(node(tree, "counts")["label"], counts)
        self.assertEqual(node(tree, "detail")["label"], detail)

    def dispatch(self, run, command, args):
        ticket = run.client.reserve()
        result = run.call(command, args, ticket)
        self.assertGreater(result.pop("sequence"), 0)
        self.assertEqual(result, {"dispatched": True})
        return ticket

    def grant(self, run, value="granted", name="notifications"):
        self.dispatch(run, "permission", dict(name=name, value=value))

    def deliver(self, run, mode="show"):
        return self.dispatch(run, "deliver_notification", payload(mode))

    def respond(self, run, ordinal):
        return self.dispatch(run, "respond_notification", {"delivery": ordinal})

    def finish(self, run, count):
        run.tap("finish")
        until(lambda: node(run.call("tree"), "finished")["label"] == str(count))

    def test_explicit_opt_in_and_no_host_fallback(self):
        base = self.inspect("user-notifications")
        for fields in [dict(offline=False, synthetic_notifications=None), dict(offline=True, synthetic_notifications=1), dict(offline=True, synthetic_notifications="true")]:
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(base, **fields), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        run = self.start(enabled=False)
        hello = run.call("hello")
        self.assertFalse(hello.get("synthetic_notifications", False))
        self.assertFalse(COMMANDS.intersection(hello["commands"]))
        self.assertNotIn("user_notifications", hello["fidelity"])
        for command, args in [("user_notifications", {}), ("deliver_notification", payload()),
                              ("respond_notification", {"delivery": 1})]:
            with self.assertRaisesRegex(EngineError, "^unsupported$"):
                run.call(command, args, "" if command == "user_notifications" else self.client.reserve())
        self.assertFalse(run.call("permissions")["waiting"])

    def test_permission_lifecycle_validation_and_missing_delegate(self):
        run = self.start()
        hello = run.call("hello")
        self.assertTrue(COMMANDS <= set(hello["commands"]))
        self.assertIs(hello["synthetic_notifications"], True)
        self.assertEqual(hello["fidelity"]["user_notifications"], "simulated")
        self.observe(run, 0, "idle", authorized=False)
        for choice in ["undetermined", "denied", "provisional"]:
            self.grant(run, choice)
            with self.assertRaisesRegex(EngineError, "^conflict$"):
                self.deliver(run)
        self.grant(run)
        for bad in [{}, dict(payload(), title=42), dict(payload(), title="x" * 129),
                    dict(payload(), body="x" * 1025), dict(payload(), title=" ", body=""),
                    dict(payload(), sound="default"), dict(payload(), badge=3),
                    dict(payload(), data={"aps": "alert"}), dict(payload(), data={"key": []}),
                    dict(payload(), data={"item": "x" * 4096})]:
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.dispatch(run, "deliver_notification", bad)
        for bad in [0, -1, 1.5, True, "1", 1 << 53]:
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.respond(run, bad)
        self.observe(run, 0, "idle")
        self.dispatch(run, "app_state", {"value": "background"})
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.deliver(run)
        self.dispatch(run, "app_state", {"value": "foreground"})
        self.deliver(run)
        self.dispatch(run, "app_state", {"value": "background"})
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 1)
        self.dispatch(run, "app_state", {"value": "foreground"})
        run.tap("detach")
        self.observe(run, 1, "presented", delegate=False)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.respond(run, 1)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.deliver(run)
        self.verify_ui(run, "1 / 0", "Received Order Ready orders/42")

    def test_exactly_once_delivery_default_action_and_no_payload_in_replies(self):
        run, sibling = self.start(), self.start()
        self.grant(run)
        grant = run.manage("grant", args={"role": "observer"})
        observer = Run(Client(CLI, grant["auth"]), run.target, self.root)
        self.addCleanup(observer.disconnect)
        grant = run.manage("grant", args={"role": "driver"})
        driver = Run(Client(CLI, grant["auth"]), run.target, self.root)
        self.addCleanup(driver.disconnect)
        with self.assertRaisesRegex(EngineError, "^denied$"):
            observer.call("user_notifications")
        with self.assertRaisesRegex(EngineError, "^denied$"):
            self.deliver(observer)
        secret = secrets.token_hex(24)
        args = payload(trace=secret)
        ticket = self.dispatch(run, "deliver_notification", args)
        replay = run.call("deliver_notification", args, ticket)
        self.assertEqual(replay["state"], "complete")
        self.assertNotIn(secret, json.dumps(replay))
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            run.call("deliver_notification", payload(), ticket)
        self.observe(driver, 1, "presented")
        self.verify_ui(run, "1 / 0", "Received Order Ready orders/42")
        with self.assertRaisesRegex(EngineError, "^denied$"):
            self.respond(observer, 1)
        ticket = self.respond(run, 1)
        replay = run.call("respond_notification", {"delivery": 1}, ticket)
        self.assertEqual(replay["state"], "complete")
        self.assertNotIn(secret, json.dumps(replay))
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 1)
        self.observe(driver, 1, "responded")
        self.verify_ui(run, "1 / 1", "Opened Order Ready orders/42")
        self.observe(sibling, 0, "idle", authorized=False)
        self.verify_ui(sibling, "0 / 0", "Ready")
        for path in self.root.glob("registry.sqlite*"):
            self.assertNotIn(secret.encode(), path.read_bytes())

    def test_suppressed_removed_replaced_and_revoked_items_cannot_be_tapped(self):
        run = self.start()
        self.grant(run)
        self.deliver(run, "suppress")
        self.observe(run, 1, "suppressed")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 1)
        self.deliver(run)
        run.tap("clear")
        self.observe(run, 2, "suppressed")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 2)
        self.deliver(run)
        self.deliver(run)
        self.observe(run, 4, "presented")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 3)
        self.grant(run, "undetermined", "*")
        # A reset plus regrant, even without an intervening status read, must
        # not revive an earlier item.
        self.grant(run)
        self.observe(run, 4, "revoked")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 4)
        self.verify_ui(run, "4 / 0", "Received Order Ready orders/42")

    def test_relaunch_retains_only_the_permission(self):
        run = self.start()
        self.grant(run)
        self.deliver(run)
        self.observe(run, 1, "presented")
        fresh = self.start(previous=run)
        self.observe(fresh, 0, "idle")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(fresh, 1)
        disabled = self.start(enabled=False, previous=fresh)
        self.assertFalse(COMMANDS.intersection(disabled.call("hello")["commands"]))

    def test_late_duplicate_and_asynchronous_completions(self):
        run = self.start()
        self.grant(run)
        self.deliver(run, "hold")
        self.observe(run, 1, "presenting")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.deliver(run)
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 1)
        self.finish(run, 1)
        self.observe(run, 1, "presented")
        self.respond(run, 1)
        self.observe(run, 1, "responded")
        self.deliver(run, "hold-tap")
        self.respond(run, 2)
        self.observe(run, 2, "responding")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.deliver(run)
        self.grant(run, "denied")
        self.observe(run, 2, "revoked", authorized=False)
        self.grant(run)
        self.deliver(run)
        self.finish(run, 2)
        self.observe(run, 3, "presented")
        self.respond(run, 3)
        self.observe(run, 3, "responded")
        self.verify_ui(run, "3 / 3", "Opened Order Ready orders/42")

    def test_exception_and_expiry_recover_without_reusing_or_leaking_an_item(self):
        run = self.start()
        self.grant(run)
        # The delegate ran before throwing. The caller must reconcile the
        # original ticket instead of treating this as a pre-dispatch failure.
        with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
            self.deliver(run, "throw")
        self.observe(run, 1, "exception")
        self.deliver(run, "hold")
        start = time.monotonic()
        for _ in range(3):
            time.sleep(8)
            run.manage("renew", ticket=self.client.reserve())
            self.observe(run, 2, "presenting")
        until(lambda: run.call("user_notifications")["state"] == "expired", timeout=9)
        self.assertGreaterEqual(time.monotonic() - start, 29)
        self.deliver(run, "suppress")
        self.finish(run, 1)
        self.observe(run, 3, "suppressed")
        with self.assertRaisesRegex(EngineError, "^conflict$"):
            self.respond(run, 3)


if __name__ == "__main__":
    unittest.main(verbosity=2)
