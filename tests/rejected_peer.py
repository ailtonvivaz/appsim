"""AC-03 protocol checks with two independent offline counter instances."""
from contextlib import ExitStack
import json
import signal
import subprocess
import time
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, node, until


class RejectedPeer(EngineCase):
    def offline(self, owner, mode):
        args = dict(self.inspect(mode), offline=True)
        target = owner.manage("launch", args=args, ticket=owner.reserve())
        run = Run(owner, target, self.root)
        self.runs.append(run)
        return run.ready()

    def pair(self, mode):
        sibling = self.offline(Client(CLI), "swift-uikit")
        self.assertIs(sibling.tap("increment")["dispatched"], True)
        initial = sibling.manage("status")["interactive_ms"]

        def check_sibling():
            status = sibling.manage("status")
            self.assertEqual(status["health"], "interactive")
            self.assertEqual(status["interactive_ms"], initial)
            self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
            sibling.manage("renew", ticket=sibling.client.reserve())

        subject = self.offline(self.client, mode)
        check_sibling()
        return subject, check_sibling

    def test_incompatible_hello_does_not_authorize_a_valid_touch(self):
        subject, check_sibling = self.pair("normal")
        with ExitStack() as channels:
            def connection(role):
                grant = subject.manage("grant", args={"role": role})
                run = Run(Client(CLI, grant["auth"]), subject.target, self.root)
                channels.callback(run.disconnect)
                return run

            reader = connection("observer")
            driver = connection("driver")
            tree = reader.call("tree")
            self.assertEqual(node(tree, "count")["label"], "0")
            x, y = center(node(tree, "increment"))
            point = dict(x=x, y=y, revision=tree["geometry"]["revision"])
            ticket = driver.client.reserve()
            # Both frames go to the same control process. A fresh bridge for
            # the second frame would make hello_required a false positive.
            requests = [
                dict(v=3, id="first", cmd="hello", auth=driver.client.auth, **subject.target),
                dict(v=2, id="second", cmd="touch", auth=driver.client.auth, ticket=ticket,
                     args=point, **subject.target),
            ]
            frames = b"".join(json.dumps(req).encode() + b"\n" for req in requests)
            bridge = subprocess.run([CLI, "control"], input=frames, capture_output=True, timeout=5)
            self.assertEqual(bridge.returncode, 0)
            self.assertFalse(bridge.stderr)
            self.assertTrue(bridge.stdout.endswith(b"\n"))
            replies = bridge.stdout.splitlines()
            self.assertEqual(len(replies), 2)
            for frame, req, expected in zip(replies, requests, ("incompatible", "hello_required")):
                reply = json.loads(frame)
                for field in ("id", "v", "instance", "generation", "ticket"):
                    self.assertTrue(reply.get(field) == req.get(field), f"wrong binding for {field}")
                self.assertFalse({"ok", "chunk", "auth"}.intersection(reply))
                self.assertEqual(reply["error"], expected)

            op = driver.client.manage("operation", ticket=ticket)
            self.assertEqual(op["state"], "reserved")
            self.assertTrue(all(op.get(key) is None for key in ("instance", "generation", "result")))
            self.assertEqual(node(reader.call("tree"), "count")["label"], "0")
            check_sibling()
            # Run.call negotiates hello on a fresh bridge. Only the confirmed
            # unused reservation may be submitted here.
            outcome = driver.call("touch", point, ticket)
            self.assertIs(outcome["dispatched"], True)
            self.assertGreater(outcome["sequence"], 0)
            until(lambda: node(reader.call("tree"), "count")["label"] == "1", timeout=4)
            self.assertEqual(driver.client.manage("operation", ticket=ticket)["state"], "complete")
        subject.cleanup()
        self.runs.remove(subject)
        check_sibling()

    def test_post_launch_stall_requires_bounded_escalation(self):
        subject, check_sibling = self.pair("ignore-stop")
        ready = subject.manage("status")
        self.assertEqual(ready["health"], "interactive")
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
            subject.tap("stall", ticket)
        stalled = self.client.wait(subject.target, lambda s: s["health"] == "stalled", limit=6)
        self.assertEqual(stalled["stage"], "running")
        self.assertEqual(stalled["interactive_ms"], ready["interactive_ms"])
        self.assertGreaterEqual(stalled["last_probe_ms"], ready["interactive_ms"])
        check_sibling()

        self.assertIs(subject.manage("stop")["accepted"], True)
        requested = time.monotonic()
        final = self.client.wait(subject.target, lambda s: s["stage"] == "exited", limit=5.5)
        self.assertLess(time.monotonic() - requested, 5.5)
        self.assertEqual(final["reason"], "requested")
        self.assertEqual(final["last_stage"], "running")
        self.assertEqual(final["cleanup"], "complete")
        self.assertEqual(final["storage"], "retained")
        self.assertEqual(final["exit_kind"], "forced")
        self.assertIs(final["exit"]["forced"], True)
        self.assertEqual(final["exit"]["signal"], signal.SIGKILL)
        elapsed = final["confirmed_ms"] - final["stopping_ms"]
        self.assertGreaterEqual(elapsed, 3000)
        self.assertLess(elapsed, 5500)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "unknown")
        until(subject.observer.gone)
        subject.cleanup()
        self.runs.remove(subject)
        check_sibling()


if __name__ == "__main__":
    unittest.main(verbosity=2)
