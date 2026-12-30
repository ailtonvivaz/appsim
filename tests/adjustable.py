"""Exercise UIKit accessibility adjustments independently of physical taps."""
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, node, until
from pointer import contact, frame


def bonus(tree):
    element, = [item for item in tree["nodes"] if item.get("label") == "Bonus"]
    return element


def action(tree, element, direction="increment"):
    x, y = center(element)
    return dict(revision=tree["geometry"]["revision"], x=x, y=y,
                target=element["adjustment"], direction=direction)


class Adjustable(EngineCase):
    def start(self):
        args = dict(self.inspect("adjustable"), offline=True, language="en-US", profile="iphone-15-pro")
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertIn("adjust", hello["commands"])
        self.assertEqual(hello["fidelity"]["adjust"], "simulated")
        self.assertIs(run.call("settle", {"quiet_ms": 100})["stable"], True)
        return run

    def state(self, run, quantity=1, extra=1, calls=0, last="Idle", taps=0, status="ready"):
        tree = run.call("tree")
        self.assertFalse(tree["partial"])
        for key, value in (("calls", calls), ("taps", taps), ("last", last)):
            self.assertEqual(node(tree, key)["label"], str(value), key)
        locked = node(tree, "locked")
        self.assertEqual(locked["role"], "slider")
        self.assertEqual(locked["value"], "1")
        self.assertIs(locked["disabled"], True)
        virtual = bonus(tree)
        self.assertNotIn("id", virtual)
        self.assertEqual(virtual["role"], "slider")
        self.assertEqual(virtual["value"], str(extra))
        targets = [virtual]
        if status == "removed":
            self.assertFalse(any(item.get("id") == "quantity" for item in tree["nodes"]))
        else:
            primary = node(tree, "quantity")
            self.assertEqual(primary["role"], "slider")
            self.assertEqual(primary["value"], str(quantity))
            if status == "ready":
                targets.append(primary)
            else:
                self.assertIs(primary[status], True)
        for item in tree["nodes"]:
            if item in targets:
                self.assertRegex(item["adjustment"], r"^[0-9a-f]{64}\Z")
            else:
                self.assertNotIn("adjustment", item)
        self.assertEqual(len({item["adjustment"] for item in targets}), len(targets))
        return tree

    def adjust(self, run, args):
        ticket = run.client.reserve()
        receipt = run.call("adjust", args, ticket)
        self.assertEqual(set(receipt), {"sequence", "dispatched"})
        self.assertIs(receipt["dispatched"], True)
        self.assertGreater(receipt["sequence"], 0)
        return ticket

    def reject(self, run, args, error="stale_target", reserved=False):
        ticket = run.client.reserve()
        with self.assertRaisesRegex(EngineError, "^" + error + "$"):
            run.call("adjust", args, ticket)
        receipt = run.client.manage("operation", ticket=ticket)
        if reserved:
            self.assertEqual(receipt["state"], "reserved")
            run.client.manage("cancel", ticket=ticket)
        else:
            self.assertEqual(receipt["state"], "rejected")
            self.assertEqual(receipt["result"], {"error": error})

    def test_native_and_virtual_callbacks_once_per_request_even_at_limits(self):
        run = self.start()
        tree = self.state(run)
        steps = (
            ("Quantity", "increment", 2, 1), ("Quantity", "increment", 2, 1),
            ("Quantity", "decrement", 1, 1), ("Quantity", "decrement", 0, 1),
            ("Quantity", "decrement", 0, 1), ("Bonus", "decrement", 0, 0),
            ("Bonus", "decrement", 0, 0), ("Bonus", "increment", 0, 1),
        )
        for calls, (name, direction, quantity, extra) in enumerate(steps, 1):
            item = bonus(tree) if name == "Bonus" else node(tree, "quantity")
            self.adjust(run, action(tree, item, direction))
            last = name + (" up" if direction == "increment" else " down")
            tree = self.state(run, quantity, extra, calls, last)

        # Prove the tap detector is live. Neither kind of tap adjusts a value.
        self.assertIs(run.tap("quantity")["dispatched"], True)
        x, y = center(bonus(tree))
        args = dict(revision=tree["geometry"]["revision"], x=x, y=y)
        self.assertIs(run.call("touch", args, self.client.reserve())["dispatched"], True)
        self.assertIs(run.call("settle", {"quiet_ms": 100})["stable"], True)
        self.state(run, 0, 1, len(steps), "Bonus up", taps=2)

    def test_changed_covered_disabled_and_removed_target_never_fall_back_to_taps(self):
        run = self.start()
        tree = self.state(run)
        original = action(tree, node(tree, "quantity"))
        self.assertIs(run.tap("change")["dispatched"], True)
        self.reject(run, original)
        tree = self.state(run, quantity=2)
        self.assertNotEqual(node(tree, "quantity")["adjustment"], original["target"])
        for button, status in (("cover", "covered"), ("disable", "disabled"), ("remove", "removed")):
            args = action(tree, node(tree, "quantity"), "decrement")
            self.assertIs(run.tap(button)["dispatched"], True)
            # Dispatch directly after the UI change, without refreshing the tree first.
            self.reject(run, args)
            changed = self.state(run, quantity=2, status=status)
            if status == "covered":
                self.assertEqual(center(node(changed, "shield")), (args["x"], args["y"]))
            self.assertIs(run.tap(button)["dispatched"], True)
            tree = self.state(run, quantity=2)
        self.adjust(run, action(tree, node(tree, "quantity"), "decrement"))
        self.state(run, calls=1, last="Quantity down")

    def test_point_and_target_must_agree_on_current_geometry(self):
        run = self.start()
        tree = self.state(run)
        args = action(tree, node(tree, "quantity"))
        wrong = ("0" if args["target"][0] != "0" else "1") + args["target"][1:]
        self.reject(run, dict(args, target=wrong))
        for item in (bonus(tree), node(tree, "locked"), node(tree, "change")):
            x, y = center(item)
            self.reject(run, dict(args, x=x, y=y))
        self.reject(run, dict(args, x=tree["geometry"]["width"]), "outside_surface")
        # A negative coordinate is invalid even before looking up the
        # surface. A positive coordinate at its edge needs native geometry.
        self.reject(run, dict(args, y=-0.1), "outside_surface", reserved=True)
        self.state(run)
        result = run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        self.assertIs(result["dispatched"], True)
        until(lambda: run.call("look")["size"] == [852, 393])
        self.assertIs(run.call("settle", {"quiet_ms": 200})["stable"], True)
        self.reject(run, args, "stale_geometry")
        rotated = self.state(run)
        self.adjust(run, action(rotated, bonus(rotated)))
        self.state(run, extra=2, calls=1, last="Bonus up")

    def test_exact_arguments_required_and_live_contact_excludes_adjust(self):
        run = self.start()
        tree = self.state(run)
        args = action(tree, node(tree, "quantity"))
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            run.call("adjust", args)
        run.disconnect()
        for key in args:
            self.reject(run, {k: v for k, v in args.items() if k != key}, "invalid_request", True)
        for target in (None, False, "a" * 63, "b" * 65, "g" * 64, "A" * 64):
            self.reject(run, dict(args, target=target), "invalid_request", True)
        for change in (dict(direction="up"), dict(direction=1), dict(direction="Increment"),
                       dict(x=True), dict(y="1"), dict(revision=True), dict(revision=1.5), dict(extra=1)):
            self.reject(run, dict(args, **change), "invalid_request", True)
        point = contact(run, "quantity")
        run.call("pointer", frame(point, "begin"), self.client.reserve())
        try:
            self.reject(run, args, "conflict")
        finally:
            run.call("pointer", frame(point, "cancel"), self.client.reserve())
        self.state(run)

    def test_observer_denial_driver_replay_and_ticket_conflict(self):
        owner = self.start()

        def peer(role):
            grant = owner.manage("grant", args={"role": role})
            return Run(Client(CLI, grant["auth"]), owner.target, self.root)

        observer, driver = peer("observer"), peer("driver")
        try:
            tree = self.state(observer)
            args = action(tree, bonus(tree), "decrement")
            self.reject(observer, args, "denied", reserved=True)
            ticket = self.adjust(driver, args)
            self.state(observer, extra=0, calls=1, last="Bonus down")
            driver.disconnect()
            replay = driver.call("adjust", args, ticket)
            self.assertEqual(replay["state"], "complete")
            with self.assertRaisesRegex(EngineError, "^conflict$"):
                driver.call("adjust", dict(args, direction="increment"), ticket)
            self.reject(owner, args)
            self.state(owner, extra=0, calls=1, last="Bonus down")
        finally:
            driver.disconnect()
            observer.disconnect()

    def test_identical_surfaces_do_not_share_targets_between_instances_or_generations(self):
        run, sibling = self.start(), self.start()
        initial = self.state(run)
        old = action(initial, node(initial, "quantity"))

        def check(other):
            tree = self.state(other)
            args = action(tree, node(tree, "quantity"))
            self.assertEqual((args["x"], args["y"]), (old["x"], old["y"]))
            self.assertNotEqual(args["target"], old["target"])
            self.reject(other, dict(args, target=old["target"]))
            self.state(other)
            self.adjust(other, args)
            self.state(other, quantity=2, calls=1, last="Quantity up")

        check(sibling)
        self.state(run)
        sibling.manage("renew", ticket=self.client.reserve())
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        source = self.inspect("adjustable")
        del source["name"]
        target = run.manage("relaunch", args=source, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.assertIs(fresh.call("settle", {"quiet_ms": 100})["stable"], True)
        check(fresh)
        self.state(sibling, quantity=2, calls=1, last="Quantity up")


if __name__ == "__main__":
    unittest.main(verbosity=2)
