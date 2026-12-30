"""Compare independent conditional readers with unconditional tree observations."""

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
import unittest

from lifecycle import CLI, Client, EngineCase, Run, node, snapshot, until


class Revisions(EngineCase):
    def observer(self, owner):
        grant = owner.manage("grant", args={"role": "observer"})
        reader = Run(Client(CLI, grant["auth"]), owner.target, self.root)
        self.addCleanup(reader.disconnect)
        return reader

    def full(self, reader):
        tree = reader.call("tree")
        self.assertNotIn("unchanged", tree)
        self.assertRegex(tree["revision"], r"^[0-9a-f]{64}$")
        self.assertTrue(tree["nodes"])
        self.assertGreater(tree["geometry"]["width"], 0)
        return tree

    def compare(self, owner, reader, owner_cache, reader_cache):
        # Hold the fixture still. Bracket the concurrent requests with full
        # observations from different credentials and different CLI processes.
        self.assertEqual(reader.call("hello")["generation"], owner.target["generation"])
        before = self.full(owner)
        self.assertIs(before["partial"], owner_cache["partial"])
        self.assertIs(before["partial"], reader_cache["partial"])
        # Every pair deliberately includes a matching revision. Never let two
        # unrelated cache misses count as proof of the unchanged path.
        self.assertIn(before["revision"], (owner_cache["revision"], reader_cache["revision"]))
        gate = Barrier(2, timeout=5)

        def conditional(client, cache):
            gate.wait()
            return client.call("tree", {"since": cache["revision"]})

        with ThreadPoolExecutor(max_workers=2) as pool:
            left = pool.submit(conditional, owner, owner_cache)
            right = pool.submit(conditional, reader, reader_cache)
            replies = left.result(), right.result()
        after = self.full(reader)
        self.assertEqual(snapshot(before), snapshot(after))
        self.assertNotEqual(replies[0]["sequence"], replies[1]["sequence"])
        for role, cache, reply in zip(("owner", "observer"), (owner_cache, reader_cache), replies):
            with self.subTest(role=role, cached=cache["revision"], current=after["revision"]):
                self.assertLess(before["sequence"], reply["sequence"])
                self.assertLess(reply["sequence"], after["sequence"])
                if not after["partial"] and cache["revision"] == after["revision"]:
                    self.assertEqual(snapshot(cache), snapshot(after))
                    self.assertEqual(set(reply), {"unchanged", "revision", "sequence"})
                    self.assertIs(reply["unchanged"], True)
                    self.assertEqual(reply["revision"], cache["revision"])
                else:
                    self.assertNotIn("unchanged", reply)
                    self.assertEqual(snapshot(reply), snapshot(after))

    def stable(self, run):
        self.assertIs(run.call("settle", {"quiet_ms": 150})["stable"], True)
        tree = self.full(run)
        self.assertIs(tree["partial"], False)
        return tree

    def rotate(self, run, previous, orientation):
        receipt = run.call("rotate", {"orientation": orientation}, self.client.reserve())
        self.assertIs(receipt["dispatched"], True)
        old = previous["geometry"]

        def resized():
            new = run.call("geometry")["geometry"]
            return (new["width"], new["height"]) == (old["height"], old["width"])

        until(resized)
        current = self.stable(run)
        self.assertGreater(current["geometry"]["revision"], old["revision"])
        self.assertNotEqual(current["revision"], previous["revision"])
        return current

    def test_independent_readers_across_gaps_resize_and_generation_change(self):
        owner = self.launch().ready()
        reader = self.observer(owner)
        initial = self.stable(owner)
        self.assertEqual(node(initial, "count")["label"], "0")
        self.compare(owner, reader, initial, initial)

        # Miss an edit, then exchange which reader presents the stale revision.
        reader.disconnect()
        self.assertTrue(owner.tap("increment")["dispatched"])
        edited = self.stable(owner)
        self.assertEqual(node(edited, "count")["label"], "1")
        self.assertEqual(edited["geometry"], initial["geometry"])
        self.assertNotEqual(edited["revision"], initial["revision"])
        self.compare(owner, reader, edited, initial)
        self.compare(owner, reader, initial, edited)
        reader.disconnect()
        self.compare(owner, reader, edited, edited)

        # After a round trip the logical dimensions and visible controls
        # agree again. An old geometry revision must still force a refresh.
        wide = self.rotate(owner, edited, "landscape")
        self.compare(owner, reader, edited, wide)
        reader.disconnect()
        upright = self.rotate(owner, wide, "portrait")
        self.assertEqual(upright["nodes"], edited["nodes"])
        self.assertNotEqual(upright["revision"], edited["revision"])
        self.compare(owner, reader, upright, edited)

        reader.disconnect()
        owner.disconnect()
        owner.manage("stop")
        self.client.wait(owner.target, lambda status: status["stage"] == "exited")
        until(owner.observer.gone)
        args = self.inspect()
        del args["name"]
        target = owner.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(owner)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], owner.target["instance"])
        self.assertNotEqual(fresh.target["generation"], owner.target["generation"])
        restored = self.stable(fresh)
        self.assertEqual(restored["nodes"], initial["nodes"])
        self.assertNotEqual(restored["revision"], initial["revision"])
        self.compare(fresh, self.observer(fresh), initial, restored)

    def test_matching_web_revisions_still_return_full_partial_trees_after_reconnect(self):
        owner = self.launch("web").ready()
        reader = self.observer(owner)

        def loaded():
            tree = self.full(owner)
            return tree["web"]["observed"] == 1 and any(
                item.get("id") == "web-status" and item.get("label") == "Ready"
                for item in tree["nodes"])

        until(loaded, timeout=12)
        first = self.full(owner)
        other = self.full(reader)
        self.assertIs(first["partial"], True)
        self.assertEqual(first["web"], {"views": 2, "observed": 1})
        self.assertEqual(snapshot(first), snapshot(other))
        reader.disconnect()
        self.compare(owner, reader, first, other)


if __name__ == "__main__":
    unittest.main(verbosity=2)
