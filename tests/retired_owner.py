"""Exercise a live but retired supervisor using the JSON protocols and debug hooks."""
from contextlib import ExitStack
import unittest

import faults
from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, node, until
from paused.retired_observer import suspended


class RetiredOwner(EngineCase):
    pause = faults.Faults.pause

    def tearDown(self):
        # Attempt cleanup of both independent owners even after a failed check.
        with ExitStack() as cleanup:
            cleanup.callback(self.temp.cleanup)
            cleanup.callback(super().tearDown)
            for run in self.runs:
                cleanup.callback(run.cleanup)
            self.runs.clear()

    def launch_offline(self, owner, name):
        args = dict(self.source, name=name, offline=True)
        target = owner.manage("launch", args=args, ticket=owner.reserve())
        run = Run(owner, target, self.root)
        self.runs.append(run)
        return run.ready()

    def relaunch(self, old, owner):
        target = owner.manage("relaunch", old.target, args=self.source, ticket=owner.reserve())
        current = Run(owner, target, self.root)
        self.runs[self.runs.index(old)] = current
        self.assertEqual(target["instance"], old.target["instance"])
        self.assertNotEqual(target["generation"], old.target["generation"])
        self.assertIs(current.ready().call("hello")["offline"], True)
        return current

    def check_data(self, run, count, saved):
        tree = run.call("tree")
        self.assertEqual(node(tree, "count")["label"], str(count))
        self.assertEqual(node(tree, "stored")["label"], f"preferences {saved} key {saved}")

    def save(self, run, count):
        for _ in range(count):
            self.assertTrue(run.tap("increment")["dispatched"])
        ticket = run.client.reserve()
        self.assertTrue(run.tap("save", ticket)["dispatched"])
        self.check_data(run, count, count)
        return ticket

    def authority(self, run):
        state = run.manage("reconcile")
        self.assertIs(state["held"], True)
        self.assertEqual((state["stage"], state["health"]), ("running", "interactive"))
        return tuple(state[key] for key in ("generation", "build", "started_ms", "spawned_ms",
                                             "interactive_ms", "expires_ms"))

    def verify_persistence(self, run, saved):
        # A cached label could otherwise hide changes to the backing store.
        run.disconnect()
        self.assertTrue(run.manage("stop")["accepted"])
        run.client.wait(run.target, lambda state: state["stage"] == "exited")
        until(lambda: not run.manage("reconcile").get("held", False))
        self.check_data(self.relaunch(run, run.client), 0, saved)

    def test_resumed_retired_supervisor_cannot_change_successor_or_sibling(self):
        source = self.inspect("normal")
        self.source = {key: source[key] for key in ("path", "build")}
        sibling = self.launch_offline(Client(CLI), "sibling")
        self.save(sibling, 2)
        old = self.launch_offline(self.client, "subject")
        save_ticket = self.save(old, 1)
        sibling.manage("renew", ticket=sibling.client.reserve())

        with ExitStack() as stack:
            # Keep a control bridge and its original generation-scoped grant.
            grant = old.manage("grant", args={"role": "driver"})["auth"]
            stale = Run(Client(CLI, grant), old.target, self.root)
            stack.callback(stale.disconnect)
            before = stale.call("tree")
            x, y = center(node(before, "increment"))
            point = dict(x=x, y=y, revision=before["geometry"]["revision"])
            old.disconnect()
            with self.pause("retired-owner") as reached:
                self.assertTrue(old.manage("stop")["accepted"])
                reached()
                resume = stack.enter_context(suspended(self.root, old.target, sibling.target))

            # The gate is gone. The kernel suspension alone now delays exit.
            fresh = Client(CLI, self.client.auth)
            retired = fresh.manage("reconcile", old.target)
            self.assertFalse(retired.get("held", False))
            self.assertEqual((retired["stage"], retired["cleanup"], retired["storage"]),
                             ("exited", "complete", "retained"))
            self.assertIsNotNone(retired["confirmed_ms"])
            current = self.relaunch(old, fresh)
            self.check_data(current, 0, 1)
            self.save(current, 3)
            self.check_data(sibling, 2, 2)
            self.assertEqual(fresh.manage("previous", old.target), retired)
            current.manage("renew", ticket=fresh.reserve())
            sibling.manage("renew", ticket=sibling.client.reserve())
            active = self.authority(current), self.authority(sibling)

            resume(current.target["generation"])

            for command in ("stop", "reconcile"):
                with self.assertRaisesRegex(EngineError, "^stale_generation$"):
                    fresh.manage(command, old.target)
            ticket = stale.client.reserve()
            with self.assertRaisesRegex(EngineError, "^stale_generation$"):
                stale.call("touch", point, ticket)
            self.assertEqual(stale.client.manage("cancel", ticket=ticket)["state"], "canceled")
            with self.assertRaisesRegex(EngineError, "^denied$"):
                stale.client.manage("status", current.target)
            self.assertEqual(fresh.manage("previous", old.target), retired)
            saved = fresh.manage("operation", ticket=save_ticket)
            self.assertEqual((saved["state"], saved["generation"]), ("complete", old.target["generation"]))
            self.assertEqual((self.authority(current), self.authority(sibling)), active)
            self.check_data(current, 3, 3)
            self.check_data(sibling, 2, 2)

        self.verify_persistence(current, 3)
        self.verify_persistence(sibling, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
