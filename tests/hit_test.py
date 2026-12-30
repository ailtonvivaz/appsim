"""Read the recipient of a logical point without sending a touch."""
import hashlib
import json
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, node, snapshot, until


def tree_hash(run, result, containers):
    # The native fixtures use integral geometry and ordinary text. Hash the
    # already filtered projection independently, without the queried point,
    # sequence, web diagnostics or hit classification.
    payload = [run.target["generation"], containers, result["geometry"],
               result["nodes"], result["partial"], result.get("scrolling", False),
               result.get("transitioning", False)]
    raw = json.dumps(payload, separators=(",", ":"), sort_keys=True, ensure_ascii=False, allow_nan=False)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


class HitTest(EngineCase):
    def start(self, mode="accessibility", *, offline=True):
        args = dict(self.inspect(mode), profile="iphone-15-pro", offline=offline, history=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertIn("hit_test", hello["commands"])
        self.assertEqual(hello["fidelity"]["hit_test"], "partial")
        self.assertIs(hello["supports_tree_containers"], True)
        self.assertIs(hello["offline"], offline)
        if mode == "web" and not offline:
            def loaded():
                tree = run.call("tree")
                return (tree.get("web") == {"views": 2, "observed": 1}
                        and any(n.get("id") == "web-status" and n.get("label") == "Ready"
                                for n in tree["nodes"]))
            until(loaded, timeout=12)
        elif mode == "web":
            # An incomplete tree is ineligible for a stable settle result.
            until(lambda: run.call("tree").get("web", {}).get("views") == 2)
        else:
            if mode == "swiftui":
                until(lambda: any(n.get("id") == "increment" for n in run.call("tree")["nodes"]))
            self.assertIs(run.call("settle", {"quiet_ms": 150})["stable"], True)
        geometry = run.call("geometry")["geometry"]
        self.assertEqual((geometry["width"], geometry["height"]), (393, 852))
        return run

    def redacted(self, result):
        encoded = json.dumps(result)
        self.assertIs(type(result.get("transitioning", False)), bool)
        for marker in ("-canary", "fixture-password", "data:text", "about:blank", "?token=", "web-secret"):
            self.assertFalse(marker in encoded, "private fixture data escaped the projection")
        for n in result["nodes"]:
            self.assertNotIn("transitioning", n)
            if n.get("secure") or n.get("web") or n["role"] == "container":
                self.assertNotIn("value", n)
            if n["role"] == "container":
                self.assertEqual(set(n), {"role", "frame", "id"} | ({"offscreen"} & set(n)))
                self.assertTrue(n["id"])
            if n.get("secure") and n.get("web"):
                self.assertNotIn("label", n)
                self.assertNotIn("id", n)

    def inspect_point(self, run, tree, point, kind, identifier=None, **options):
        x, y = point
        args = dict(x=x, y=y, revision=tree["geometry"]["revision"], **options)
        reply = run.call("hit_test", args)
        self.redacted(reply)
        self.assertGreater(reply["sequence"], tree["sequence"])
        self.assertEqual(set(reply), set(tree) | {"hit"})
        self.assertNotIn("unchanged", reply)
        self.assertIs(reply["partial"], kind == "partial")
        self.assertEqual({k: v for k, v in snapshot(reply).items() if k != "hit"}, snapshot(tree))
        self.assertEqual(reply["revision"], tree_hash(run, reply, options.get("containers", False)))
        hit = reply["hit"]
        if identifier is None:
            self.assertEqual(hit, {"kind": kind})
            return reply
        self.assertEqual(set(hit), {"kind", "index"})
        self.assertEqual(hit["kind"], kind)
        index = hit["index"]
        self.assertIs(type(index), int)
        self.assertTrue(0 <= index < len(reply["nodes"]))
        item = reply["nodes"][index]
        self.assertEqual(item.get("id"), identifier)
        self.assertNotEqual(item["role"], "container")
        self.assertFalse(item.get("offscreen"))
        left, top, width, height = item["frame"]
        self.assertTrue(left <= x < left + width and top <= y < top + height, item)
        return reply

    def test_observer_resolves_exact_leaf_and_redacted_field_without_mutation(self):
        owner = self.start()
        token = owner.manage("grant", args={"role": "observer"})["auth"]
        reader = Run(Client(CLI, token), owner.target, self.root)
        try:
            hello = reader.call("hello")
            self.assertIs(hello["can_drive"], False)
            self.assertIn("hit_test", hello["commands"])
            baseline = owner.call("tree", {"containers": True})
            self.assertEqual(node(baseline, "group")["frame"], [24, 90, 320, 190])
            self.assertEqual(node(baseline, "rename")["frame"], [44, 216, 280, 44])
            plain = reader.call("tree")
            self.assertFalse(any(n["role"] == "container" for n in plain["nodes"]))
            self.assertEqual([n for n in baseline["nodes"] if n["role"] != "container"], plain["nodes"])
            compact = self.inspect_point(reader, plain, (184, 238), "exact", "rename")
            explicit = self.inspect_point(reader, plain, (184, 238), "exact", "rename", containers=False)
            self.assertEqual(snapshot(compact), snapshot(explicit))
            expanded = self.inspect_point(reader, baseline, (184, 238), "exact", "rename", containers=True)
            self.assertGreater(expanded["hit"]["index"], compact["hit"]["index"])
            self.assertNotEqual(expanded["revision"], compact["revision"])
            secret = self.inspect_point(reader, baseline, (184, 164), "exact", "secret", containers=True)
            item = secret["nodes"][secret["hit"]["index"]]
            self.assertEqual(item["role"], "textField")
            self.assertIs(item["secure"], True)
            self.assertFalse(owner.call("look")["keyboardUp"])
            self.assertEqual(snapshot(owner.call("tree", {"containers": True})), snapshot(baseline))
            for observation, containers in ((compact, False), (expanded, True)):
                result = reader.call("tree", {"containers": containers, "since": observation["revision"]})
                self.assertIs(result["unchanged"], True)
                self.assertEqual(result["revision"], observation["revision"])

            point = dict(x=184, y=238, revision=plain["geometry"]["revision"])
            ticket = reader.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                reader.call("hit_test", point, ticket)
            with self.assertRaisesRegex(EngineError, "^denied$"):
                reader.call("touch", point, ticket)
            self.assertEqual(reader.client.manage("operation", ticket=ticket)["state"], "reserved")
            self.assertEqual(snapshot(owner.call("tree", {"containers": True})), snapshot(baseline))
            self.assertNotIn("-canary", json.dumps(owner.manage("history")))
        finally:
            reader.disconnect()

    def test_adjustable_halves_share_only_their_public_ancestor(self):
        run = self.start()
        for containers in (False, True):
            options = dict(containers=containers)
            tree = run.call("tree", options)
            self.assertEqual(node(tree, "adjustable-row")["frame"], [24, 528, 208, 48])
            left = self.inspect_point(run, tree, (76, 552), "grouped", "adjustable-row", **options)
            right = self.inspect_point(run, tree, (180, 552), "grouped", "adjustable-row", **options)
            self.assertEqual(snapshot(left), snapshot(right))
            row = left["nodes"][left["hit"]["index"]]
            self.assertEqual((row["role"], row["label"], row["value"]), ("slider", "Adjust count", "0"))
            self.assertEqual(node(run.call("tree"), "row-count")["label"], "Count 0")

    def test_swiftui_proxy_is_grouped_and_does_not_increment(self):
        run = self.start("swiftui")
        for containers in (False, True):
            tree = run.call("tree", {"containers": containers})
            p = center(node(tree, "increment"))
            self.inspect_point(run, tree, p, "grouped", "increment", containers=containers)
            self.assertEqual(node(run.call("tree"), "count")["label"], "0")

    def test_coincident_virtual_proxies_are_ambiguous_without_a_winner(self):
        run = self.start()
        initial = run.call("tree", {"containers": True})
        ids = {"proxy-first", "proxy-second"}
        self.assertTrue((ids | {"proxy-pair"}).isdisjoint(n.get("id") for n in initial["nodes"]))
        self.inspect_point(run, initial, (184, 644), "none", containers=True)
        toggle = dict(x=184, y=644, revision=initial["geometry"]["revision"])
        self.assertTrue(run.call("touch", toggle, self.client.reserve())["dispatched"])
        for containers in (False, True):
            with self.subTest(containers=containers):
                options = dict(containers=containers)
                tree = run.call("tree", options)
                proxies = [n for n in tree["nodes"] if n.get("id") in ids]
                self.assertCountEqual([n["id"] for n in proxies], ids)
                for item in proxies:
                    self.assertEqual(item["role"], "button")
                    self.assertEqual(item["frame"], [24, 616, 320, 56])
                self.assertEqual(any(n.get("id") == "proxy-pair" for n in tree["nodes"]), containers)
                for point in ((76, 644), (184, 644), (292, 644)):
                    self.inspect_point(run, tree, point, "ambiguous", **options)
                self.inspect_point(run, tree, (344, 644), "none", **options)
                self.inspect_point(run, tree, (184, 238), "exact", "rename", **options)
                self.assertIs(run.call("tree", dict(options, since=tree["revision"]))["unchanged"], True)
        self.assertTrue(run.call("touch", toggle, self.client.reserve())["dispatched"])
        restored = run.call("tree", {"containers": True})
        self.assertEqual(snapshot(restored), snapshot(initial))
        self.inspect_point(run, restored, (184, 644), "none", containers=True)

    def test_identified_container_inert_label_and_hidden_groups_are_not_recipients(self):
        run = self.start()
        tree = run.call("tree", {"containers": True})
        ids = {n.get("id") for n in tree["nodes"]}
        for name in ("hidden", "excluded", "transparent"):
            self.assertNotIn(name, ids)
            self.assertNotIn(name + "-child", ids)
        for name in ("heading", "anonymous-child", "row-count"):
            with self.subTest(label=name):
                self.inspect_point(run, tree, center(node(tree, name)), "none", containers=True)
        # Inside the group gutter, at the right (exclusive) edge of Rename,
        # in excluded content, and just inside the phone's lower right edge.
        for p in ((30, 200), (324, 238), (184, 442), (392.75, 851.5)):
            with self.subTest(point=p):
                self.inspect_point(run, tree, p, "none", containers=True)
        self.inspect_point(run, tree, (323.5, 238.25), "exact", "rename", containers=True)

    def test_opaque_cover_prevents_selecting_a_button_by_frame_alone(self):
        run = self.start("normal")
        tree = run.call("tree")
        self.inspect_point(run, tree, center(node(tree, "increment")), "exact", "increment")
        self.inspect_point(run, tree, center(node(tree, "covered")), "none")
        self.assertEqual(node(run.call("tree"), "count")["label"], "0")

    def test_budget_exhaustion_suppresses_even_an_early_exact_match(self):
        run = self.start()
        initial = run.call("tree", {"containers": True})
        self.assertEqual(center(node(initial, "budget")), (184, 376))
        self.inspect_point(run, initial, (184, 376), "exact", "budget", containers=True)
        toggle = dict(x=184, y=376, revision=initial["geometry"]["revision"])
        self.assertTrue(run.call("touch", toggle, self.client.reserve())["dispatched"])
        for containers in (False, True):
            options = dict(containers=containers)
            tree = run.call("tree", options)
            self.assertIs(tree["partial"], True)
            for point in ((184, 238), (184, 500), (375, 700)):
                result = self.inspect_point(run, tree, point, "partial", **options)
                repeat = run.call("tree", dict(options, since=result["revision"]))
                self.assertNotIn("unchanged", repeat)
                self.assertEqual(snapshot(repeat), snapshot(tree))
        # Reaching the millionth virtual element changes the toggle's label.
        self.assertTrue(run.call("touch", toggle, self.client.reserve())["dispatched"])
        restored = run.call("tree", {"containers": True})
        self.assertEqual(snapshot(restored), snapshot(initial))
        self.inspect_point(run, restored, (184, 238), "exact", "rename", containers=True)

    def test_offline_web_views_never_select_a_native_fallback(self):
        # The networking policy may prevent the WebKit process from starting.
        # The answer must stay partial even if both views have no document.
        run = self.start("web")
        for containers in (False, True):
            tree = run.call("tree", {"containers": containers})
            self.assertEqual(tree["web"]["views"], 2)
            reply = run.call("hit_test", dict(x=104, y=272,
                                             revision=tree["geometry"]["revision"],
                                             containers=containers))
            self.redacted(reply)
            self.assertIs(reply["partial"], True)
            self.assertEqual(reply["hit"], {"kind": "partial"})
            self.assertEqual(reply["web"]["views"], 2)
            self.assertEqual(reply["revision"], tree_hash(run, reply, containers))

    def test_web_tree_stays_partial_and_private_at_every_point(self):
        # The fixture only uses embedded HTML and a data URL. Exercise the
        # populated main document separately from offline process restrictions.
        run = self.start("web", offline=False)
        for containers in (False, True):
            tree = run.call("tree", {"containers": containers})
            self.assertEqual(tree["web"], {"views": 2, "observed": 1})
            self.assertEqual(node(tree, "web-go")["label"], "Continue")
            secret, = [n for n in tree["nodes"] if n.get("web") and n.get("secure")]
            for p in (center(node(tree, "web-go")), center(secret), center(node(tree, "web-name")),
                      (100, 590), center(node(tree, "web-status"))):
                with self.subTest(point=p, containers=containers):
                    self.inspect_point(run, tree, p, "partial", containers=containers)
            self.assertFalse(run.call("look")["keyboardUp"])
            self.assertEqual(snapshot(run.call("tree", {"containers": containers})), snapshot(tree))

    def test_rejects_invalid_filters_limits_and_a_real_stale_geometry(self):
        run = self.start()
        initial = run.call("tree")
        query = dict(x=184, y=238, revision=initial["geometry"]["revision"])
        for key in query:
            with self.subTest(missing=key), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("hit_test", {k: v for k, v in query.items() if k != key})
        bad = [dict(containers=v) for v in (None, 0, 1, "true", [], {})]
        bad.extend((dict(x=False), dict(y="238"), dict(revision=True), dict(revision=-1), dict(revision=1.0),
                    dict(revision=initial["revision"]), dict(since=initial["revision"]), dict(index=0)))
        for change in bad:
            with self.subTest(change=change), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("hit_test", dict(query, **change))
        for x, y in ((-.01, 1), (1, -.01), (393, 238), (184, 852), (65536, 0), (0, 65536)):
            with self.subTest(x=x, y=y), self.assertRaisesRegex(EngineError, "^outside_surface$"):
                run.call("hit_test", dict(query, x=x, y=y))
        self.assertEqual(snapshot(run.call("tree")), snapshot(initial))
        self.assertTrue(run.call("rotate", {"orientation": "landscape"}, self.client.reserve())["dispatched"])
        until(lambda: run.call("geometry")["geometry"]["width"] == 852)
        self.assertTrue(run.call("settle", {"quiet_ms": 200})["stable"])
        rotated = run.call("tree")
        self.assertNotEqual(rotated["geometry"]["revision"], query["revision"])
        with self.assertRaisesRegex(EngineError, "^stale_geometry$"):
            run.call("hit_test", query)
        self.inspect_point(run, rotated, center(node(rotated, "rename")), "exact", "rename")


if __name__ == "__main__":
    unittest.main(verbosity=2)
