"""Check the observation immediately following an expired UI dispatch."""
import unittest

from lifecycle import EngineCase, EngineError, center, exchange, node


class ReadDeadline(EngineCase):
    def test_read_can_wait_for_prior_expired_contact_to_drain(self):
        # touchesBegan deliberately occupies the main queue for 550 ms.
        # A following read has a fresh deadline. It must not inherit the
        # expired request's deadline, nor dispatch the contact a second time.
        args = dict(self.inspect("input"), offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        tree = run.call("tree")
        x, y = center(node(tree, "delayed"))
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
            exchange(run.proc, 2, self.client.auth, "long_press", run.target,
                     dict(x=x, y=y, ms=100, revision=tree["geometry"]["revision"]), ticket, timeout_ms=250)
        observed = exchange(run.proc, 2, self.client.auth, "tree", run.target, timeout_ms=2000)
        self.assertEqual(node(observed, "delayed")["label"], "canceled")
        self.assertEqual(node(observed, "motion")["label"], "swipes 0 holds 0")
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "unknown")


if __name__ == "__main__":
    unittest.main(verbosity=2)
