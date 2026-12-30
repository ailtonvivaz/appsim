"""Optional native container observations through an independent UIKit app."""
import json
import unittest

from lifecycle import EngineCase, EngineError, center, node, snapshot


class Accessibility(EngineCase):
    def start(self):
        args = dict(self.inspect("accessibility"), offline=True)
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        self.assertIs(run.call("settle", {"quiet_ms": 150})["stable"], True)
        return run

    def assert_unchanged(self, run, tree, **args):
        result = run.call("tree", dict(args, since=tree["revision"]))
        self.assertEqual(set(result), {"sequence", "revision", "unchanged"})
        self.assertIs(result["unchanged"], True)
        self.assertEqual(result["revision"], tree["revision"])
        self.assertGreater(result["sequence"], tree["sequence"])

    def test_expansion_adds_only_identified_visible_containers_and_keeps_secure_leaves(self):
        run = self.start()
        default = run.call("tree")
        self.assertEqual(snapshot(default), snapshot(run.call("tree", {"containers": False})))
        expanded = run.call("tree", {"containers": True})
        self.assertEqual(expanded["geometry"], default["geometry"])
        self.assertFalse(any(n["role"] == "container" for n in default["nodes"]))
        self.assertEqual([n for n in expanded["nodes"] if n["role"] != "container"], default["nodes"])
        for tree in (default, expanded):
            self.assertIs(tree["partial"], False)
            ids = [item.get("id") for item in tree["nodes"]]
            for identifier in ("heading", "secret", "rename", "anonymous-child", "budget"):
                self.assertEqual(ids.count(identifier), 1)
            for hidden in ("hidden", "excluded", "transparent"):
                self.assertNotIn(hidden, ids)
                self.assertNotIn(hidden + "-child", ids)
            secret = node(tree, "secret")
            self.assertEqual(secret["role"], "textField")
            self.assertIs(secret["secure"], True)
            self.assertNotIn("value", secret)
            serialized = json.dumps(tree)
            for marker in ("secure-text-canary", "secure-value-canary", "group-value-canary",
                           "group-label-canary", "anonymous-label-canary"):
                self.assertFalse(marker in serialized, "unexpected accessibility disclosure")

        self.assertNotIn("group", [n.get("id") for n in default["nodes"]])
        containers = [item for item in expanded["nodes"] if item["role"] == "container"]
        self.assertEqual([item.get("id") for item in containers].count("group"), 1)
        for item in containers:
            self.assertTrue(item.get("id"))
            self.assertNotIn("label", item)
            self.assertNotIn("value", item)
            self.assertNotEqual(item["frame"], [12, 74, 344, 266])  # Unidentified wrapper.
        self.assertEqual(node(expanded, "group")["frame"], [24, 90, 320, 190])
        self.assertEqual(node(expanded, "rename")["frame"], [44, 216, 280, 44])

    def test_adjustable_row_keeps_touch_targets_private_in_both_projections(self):
        run = self.start()

        def observe(expected):
            plain = run.call("tree")
            expanded = run.call("tree", {"containers": True})
            for tree in (plain, expanded):
                self.assertIs(tree["partial"], False)
                serialized = json.dumps(tree)
                for marker in ("more-canary", "less-canary", "row-label-canary", "row-value-canary"):
                    self.assertFalse(marker in serialized, "adjustable row exposed a child")
                rows = [n for n in tree["nodes"] if n.get("id") == "adjustable-row"]
                self.assertEqual(len(rows), 1)
                row = rows[0]
                self.assertEqual(row["role"], "slider")
                self.assertEqual(row["label"], "Adjust count")
                self.assertEqual(row["value"], str(expected))
                self.assertFalse(any(row.get(k) for k in ("covered", "offscreen", "disabled")))
                self.assertEqual(node(tree, "row-count")["label"], f"Count {expected}")
            self.assertEqual(node(plain, "adjustable-row"), node(expanded, "adjustable-row"))
            return expanded

        tree = observe(0)
        # The two equal halves of the public row frame receive ordinary taps.
        for fraction, expected in ((0.75, 1), (0.25, 0)):
            x, y, width, height = node(tree, "adjustable-row")["frame"]
            tap = dict(x=x + width * fraction, y=y + height / 2,
                       revision=tree["geometry"]["revision"])
            self.assertTrue(run.call("touch", tap, self.client.reserve())["dispatched"])
            tree = observe(expected)

    def test_only_expanded_revision_changes_when_a_group_is_renamed(self):
        run = self.start()
        default = run.call("tree")
        expanded = run.call("tree", {"containers": True, "since": default["revision"]})
        self.assertNotIn("unchanged", expanded)
        self.assertNotEqual(expanded["revision"], default["revision"])
        self.assert_unchanged(run, default)
        self.assert_unchanged(run, expanded, containers=True)
        self.assertTrue(run.tap("rename")["dispatched"])
        self.assert_unchanged(run, default, containers=False)
        self.assertEqual(snapshot(run.call("tree")), snapshot(default))
        changed = run.call("tree", {"containers": True, "since": expanded["revision"]})
        self.assertNotIn("unchanged", changed)
        self.assertIs(changed["partial"], False)
        self.assertNotEqual(changed["revision"], expanded["revision"])
        expected = [dict(item, id="group-renamed") if item.get("id") == "group" else item
                    for item in expanded["nodes"]]
        self.assertEqual(changed["nodes"], expected)
        self.assertEqual(changed["geometry"], expanded["geometry"])
        self.assert_unchanged(run, changed, containers=True)

    def test_sparse_virtual_list_stops_before_the_tail_and_never_returns_unchanged(self):
        run = self.start()
        initial = run.call("tree", {"containers": True})
        self.assertIs(initial["partial"], False)
        x, y = center(node(initial, "budget"))
        toggle = dict(x=x, y=y, revision=initial["geometry"]["revision"])
        self.assertTrue(run.call("touch", toggle, self.client.reserve())["dispatched"])
        for args in ({}, {"containers": True}):
            with self.subTest(args=args):
                first = run.call("tree", args)
                self.assertIs(first["partial"], True)
                self.assertIn("nodes", first)
                repeated = run.call("tree", dict(args, since=first["revision"]))
                self.assertNotIn("unchanged", repeated)
                self.assertIs(repeated["partial"], True)
                self.assertEqual(snapshot(repeated), snapshot(first))

        # Use the known coordinates to recover even if the partial result
        # omitted the button. A complete traversal would change its label.
        self.assertTrue(run.call("touch", toggle, self.client.reserve())["dispatched"])
        restored = run.call("tree", {"containers": True})
        self.assertIs(restored["partial"], False)
        self.assertEqual(snapshot(restored), snapshot(initial))
        self.assert_unchanged(run, restored, containers=True)

    def test_containers_requires_a_boolean(self):
        run = self.start()
        for value in (None, 0, 1, "true", "false", [], {}):
            with self.subTest(value=value), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("tree", {"containers": value})
        self.assertIs(run.call("tree")["partial"], False)


if __name__ == "__main__":
    unittest.main(verbosity=2)
