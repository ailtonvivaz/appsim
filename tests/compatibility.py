"""Exercise two trusted local engines against the same disposable counter."""
import hashlib
import os
from pathlib import Path
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, ROOT, Run, node, until


@unittest.skipUnless(os.environ.get("APPSIM_PREVIOUS_CLI"), "no compatible earlier engine supplied")
class Compatibility(EngineCase):
    def test_both_directions_across_live_reads_and_stopped_data(self):
        old = Path(os.environ["APPSIM_PREVIOUS_CLI"]).resolve(strict=True)
        self.assertNotEqual(hashlib.sha256(old.read_bytes()).digest(),
                            hashlib.sha256(CLI.read_bytes()).digest())
        previous = Client(old, self.client.auth)
        current = self.client
        app = ROOT / "build/fixtures/normal/Counter.app"
        path = {"path": str(app)}
        build = previous.manage("inspect", args=path)["build"]
        self.assertEqual(current.manage("inspect", args=path)["build"], build)
        source = dict(path, build=build)
        # Use only common, non-networked fixture behavior. Each installed
        # engine must finish its own generation before the next takes over.
        last, home = None, None
        generations = set()
        for count, (owner, peer) in enumerate(((previous, current), (current, previous),
                                               (previous, current), (current, previous)), 1):
            if last is None:
                target = owner.manage("launch", args=dict(source, name="compatible"),
                                      ticket=owner.reserve())
            else:
                target = owner.manage("relaunch", last.target, args=source, ticket=owner.reserve())
                self.runs.remove(last)
            run = Run(owner, target, self.root)
            self.runs.append(run)
            run.ready()
            self.assertNotIn(run.target["generation"], generations)
            generations.add(run.target["generation"])
            directory = self.root / "instances" / run.target["instance"] / "home"
            if last is None:
                home = directory.stat()
            else:
                self.assertEqual(run.target["instance"], last.target["instance"])
                self.assertTrue(os.path.samestat(directory.stat(), home))
                self.assertEqual(last.manage("previous")["stage"], "exited")
                with self.assertRaisesRegex(EngineError, "^stale_generation$"):
                    last.manage("stop")

            # Use the opposite bridge with a read-only grant. It must see
            # fresh state without extending or owning the current generation.
            auth = run.manage("grant", args={"role": "observer"})["auth"]
            observer = Run(Client(peer.executable, auth), run.target, self.root)
            try:
                self.assertEqual(observer.call("hello")["build"], build)
                tree = observer.call("tree")
                self.assertEqual(node(tree, "count")["label"], "0")
                key = str(count - 1) if count > 1 else "empty"
                self.assertEqual(node(tree, "stored")["label"], f"preferences {count - 1} key {key}")
                with self.assertRaisesRegex(EngineError, "^denied$"):
                    observer.manage("stop")
                for _ in range(count):
                    self.assertTrue(run.tap("increment")["dispatched"])
                self.assertTrue(run.tap("save")["dispatched"])
                tree = observer.call("tree")
                self.assertEqual(node(tree, "count")["label"], str(count))
                self.assertEqual(node(tree, "stored")["label"], f"preferences {count} key {count}")
            finally:
                observer.disconnect()
            run.disconnect()
            run.manage("stop")
            status = owner.wait(run.target, lambda value: value["stage"] == "exited")
            self.assertEqual((status["cleanup"], status["storage"]), ("complete", "retained"))
            until(run.observer.gone)
            self.assertFalse(list(self.root.glob("*.sock")))
            self.assertFalse(list(self.root.glob("*.peer")))
            last = run
        self.assertEqual(len(generations), 4)
        for client in (previous, current):
            self.assertEqual(client.manage("inspect", args=path)["build"], build)


if __name__ == "__main__":
    unittest.main(verbosity=2)
