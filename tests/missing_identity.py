"""Debug-only JSON coverage for a temporary loss of child identity at exit."""
from contextlib import ExitStack
import unittest

import retired_owner
from lifecycle import CLI, Client, EngineCase, EngineError
from paused.identity_observer import exercise


class MissingIdentity(EngineCase):
    launch_offline = retired_owner.RetiredOwner.launch_offline
    check_data = retired_owner.RetiredOwner.check_data
    save = retired_owner.RetiredOwner.save
    relaunch = retired_owner.RetiredOwner.relaunch

    def tearDown(self):
        with ExitStack() as cleanup:
            cleanup.callback(self.temp.cleanup)
            cleanup.callback(super().tearDown)
            for run in self.runs:
                cleanup.callback(run.cleanup)
            self.runs.clear()

    def test_unconfirmed_child_blocks_retirement_until_identity_returns(self):
        source = self.inspect("normal")
        self.source = {key: source[key] for key in ("path", "build")}
        sibling = self.launch_offline(Client(CLI), "sibling")
        self.save(sibling, 2)
        run = self.launch_offline(self.client, "subject")
        saved = self.save(run, 1)
        run.disconnect()
        sibling.manage("renew", ticket=sibling.client.reserve())
        disposer = Client(CLI, run.manage("grant", args={"role": "dispose"})["auth"])
        exit_evidence = {}

        def stop():
            self.assertTrue(run.manage("stop")["accepted"])

        def blocked():
            fresh = Client(CLI, self.client.auth)
            state = fresh.manage("status", run.target)
            self.assertEqual((state["stage"], state["cleanup"], state["storage"]),
                             ("stopping", "blocked", "retained"))
            self.assertIs(state["reconcile_required"], True)
            self.assertIsNone(state["confirmed_ms"])
            self.assertIsNotNone(state["exit"])
            exit_evidence.update({key: state[key] for key in ("exit", "reason", "stopping_ms")})
            for command in ("reconcile", "stop"):
                with self.assertRaisesRegex(EngineError, "^cleanup_blocked$"):
                    fresh.manage(command, run.target)
            with self.assertRaisesRegex(EngineError, "^not_ready$"):
                run.call("tree")
            run.disconnect()
            for client, command, args in (
                (fresh, "relaunch", self.source),
                (fresh, "clone", {"name": "copy", "include_data": True}),
                (disposer, "dispose", {}),
            ):
                ticket = client.reserve()
                with self.assertRaisesRegex(EngineError, "^busy$"):
                    client.manage(command, run.target, args, ticket)
                self.assertEqual(client.manage("operation", ticket=ticket)["state"], "reserved")
                self.assertEqual(client.manage("cancel", ticket=ticket)["state"], "canceled")
            self.assertEqual(fresh.manage("operation", ticket=saved)["state"], "complete")
            self.assertEqual(run.manage("status")["cleanup"], "blocked")
            self.check_data(sibling, 2, 2)

        def recover():
            fresh = Client(CLI, self.client.auth)
            state = fresh.manage("reconcile", run.target)
            self.assertEqual((state["stage"], state["cleanup"], state["storage"]),
                             ("exited", "complete", "retained"))
            self.assertGreaterEqual(state["confirmed_ms"], state["stopping_ms"])
            self.assertEqual({key: state[key] for key in exit_evidence}, exit_evidence)
            self.assertEqual(run.manage("reconcile"), state)
            self.check_data(sibling, 2, 2)

        exercise(self.root, run.target, sibling.target, stop, blocked, recover)
        # Reopen both preferences and the simulated keychain in a fresh app.
        current = self.relaunch(run, Client(CLI, self.client.auth))
        self.check_data(current, 0, 1)
        self.check_data(sibling, 2, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
