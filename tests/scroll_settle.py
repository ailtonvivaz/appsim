"""A stable layout can still consume the next tap during scroll deceleration."""
import hashlib
import secrets
import unittest

from hit_test import tree_hash
from lifecycle import EngineCase, center, exchange, node, snapshot
from visual_pairs import decode


class ScrollSettle(EngineCase):
    def start(self):
        args = dict(self.inspect("scroll-settle"), profile="iphone-17-pro", offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        self.app = self.track(target).ready()
        self.app.call("hello")
        self.settle()
        tree = self.app.call("tree")
        self.idle(tree)
        self.assertEqual(node(tree, "accepted")["label"], "0")
        return tree

    def settle(self, quiet=150, timeout=3000):
        result = exchange(self.app.proc, 2, self.client.auth, "settle", self.app.target,
                          {"quiet_ms": quiet}, timeout_ms=timeout)
        self.assertTrue(result["stable"], result)
        self.assertGreaterEqual(result["elapsed_ms"], quiet)
        return result["revision"]

    def tap(self, name):
        self.assertTrue(self.app.tap(name)["dispatched"])

    def pixels(self):
        # Compare decoded pixels independently of PNG metadata and filters.
        shot = self.app.call("shot", {"scale": 1})
        size = shot["geometry"]
        _, rows = decode(shot["data"], size["width"], size["height"], "srgb")
        digest = hashlib.sha256()
        for row in rows:
            digest.update(row)
        return digest.digest()

    def idle(self, tree):
        self.assertFalse(tree["partial"])
        self.assertNotIn("scrolling", tree)
        self.assertFalse(any("scrolling" in item for item in tree["nodes"]))

    def moving(self, tree, key="target"):
        self.assertFalse(tree["partial"])
        self.assertIs(tree["scrolling"], True)
        self.assertIs(node(tree, key)["scrolling"], True)
        self.assertNotIn("scrolling", node(tree, "peer"))

    def test_unchanged_pixels_and_bounds_wait_for_the_glide_to_finish(self):
        start = self.start()
        pixels = self.pixels()
        self.tap("hold")
        active = self.app.call("tree", {"since": start["revision"]})
        self.moving(active)
        self.assertNotEqual(active["revision"], start["revision"])
        self.assertEqual(active["geometry"], start["geometry"])
        stripped = [{k: v for k, v in n.items() if k != "scrolling"} for n in active["nodes"]]
        self.assertEqual(stripped, start["nodes"])
        self.assertEqual(self.pixels(), pixels)

        x, y = center(node(start, "target"))
        point = dict(x=x, y=y, revision=start["geometry"]["revision"])
        observed = self.app.call("hit_test", point)
        self.moving(observed)
        self.assertEqual(observed["revision"], active["revision"])
        self.assertEqual(tree_hash(self.app, observed, False), active["revision"])
        self.assertEqual(observed["nodes"][observed["hit"]["index"]]["id"], "target")
        self.assertTrue(self.app.call("touch", point, self.client.reserve())["dispatched"])
        self.assertEqual(snapshot(self.app.call("tree")), snapshot(active))

        # The held state stays fixed until this button starts a finite glide.
        # No polling for an idle sample or second tap can rescue an early reply.
        self.tap("coast")
        revision = self.settle()
        self.assertEqual(revision, start["revision"])
        released = self.app.call("tree", {"since": active["revision"]})
        self.idle(released)
        self.assertEqual(snapshot(released), snapshot(start))
        self.assertTrue(self.app.call("touch", point, self.client.reserve())["dispatched"])
        self.assertEqual(node(self.app.call("tree"), "accepted")["label"], "1")

    def test_continuous_glide_times_out_but_does_not_block_a_sibling(self):
        self.start()
        self.tap("hold")
        active = self.app.call("tree")
        self.moving(active)
        result = exchange(self.app.proc, 2, self.client.auth, "settle", self.app.target,
                          {"quiet_ms": 100}, timeout_ms=550)
        self.assertIs(result["stable"], False)
        self.assertEqual(result["reason"], "timeout")
        self.assertNotIn("revision", result)
        self.assertEqual(snapshot(self.app.call("tree")), snapshot(active))
        self.tap("peer")
        updated = self.app.call("tree")
        self.moving(updated)
        self.assertEqual(node(updated, "peer-count")["label"], "1")
        self.assertEqual(node(updated, "accepted")["label"], "0")

    def test_hidden_parent_and_offscreen_sibling_do_not_prevent_settling(self):
        self.start()
        self.tap("exclude")
        tree = self.app.call("tree")
        self.assertEqual(node(tree, "ignored")["label"], "2")
        self.idle(tree)
        self.assertEqual(self.settle(timeout=1200), tree["revision"])
        self.tap("target")
        self.assertEqual(node(self.app.call("tree"), "accepted")["label"], "1")

    def test_real_edge_bounce_finishes_before_the_next_action(self):
        tree = self.start()
        x, y = center(node(tree, "spring"))
        contact = dict(x=x, pointer_id=secrets.token_hex(16), revision=tree["geometry"]["revision"])

        def frame(phase, offset, **options):
            args = dict(contact, phase=phase, y=y + offset, **options)
            self.assertTrue(self.app.call("pointer", args, self.client.reserve())["dispatched"])

        frame("begin", -80, tap_count=1)
        for offset in (-44, -12, 24, 60):
            frame("move", offset)
        dragging = self.app.call("tree")
        frame("end", 76)
        self.moving(dragging, "spring")
        revision = self.settle()
        released = self.app.call("tree")
        self.idle(released)
        self.assertEqual(released["revision"], revision)
        self.tap("inspect")
        report = node(self.app.call("tree"), "report")
        self.assertEqual(report["label"], "drag 1 pull 1 end 1 idle 1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
