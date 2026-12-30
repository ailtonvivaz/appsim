"""Exercise synthetic reads through the public protocol and the app's iOS APIs."""
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until
from counter import pixel


class SampleLibraries(EngineCase):
    def start(self, enabled=True):
        args = dict(self.inspect("sample-libraries"), offline=True)
        if enabled:
            args["sample_libraries"] = True
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertEqual(hello["commands"].count("sample_libraries"), int(enabled))
        if enabled:
            self.assertIs(hello["sample_libraries"], True)
            self.assertEqual(hello["fidelity"]["sample_libraries"], "partial")
        else:
            self.assertNotIn("sample_libraries", hello)
            self.assertNotIn("sample_libraries", hello["fidelity"])
        self.labels(run, title="Sample libraries" if enabled else "Samples unavailable")
        return run

    def labels(self, run, **expected):
        actual = {}

        def matches():
            tree = run.call("tree")
            actual.clear()
            actual.update({n["id"]: n.get("label") for n in tree["nodes"] if n.get("id") in expected})
            return actual == expected

        try:
            until(matches)
        except AssertionError:
            self.assertEqual(actual, expected)
            raise

    def permission(self, run, name, value):
        reply = run.call("permission", {"name": name, "value": value}, self.client.reserve())
        self.assertIs(reply["dispatched"], True)
        self.assertEqual(run.call("permissions")["states"][name], value)

    def observe(self, run, contacts, calendar, photos):
        state = run.call("sample_libraries")
        sequence = state.pop("sequence")
        self.assertIs(type(sequence), int)
        self.assertGreater(sequence, 0)
        self.assertEqual(state, dict(contacts=contacts, calendar=calendar, photos=photos))
        self.assertIs(run.tap("read")["dispatched"], True)
        self.labels(run,
                    contacts=["Contacts unavailable", "Avery Stone", "Avery Stone, Robin Vale"][contacts],
                    calendar="Garden walk, Sketch workshop" if calendar else "No events",
                    photos=["No pictures", "320x240", "320x240, 240x320"][photos],
                    image=["No selection", "Preview 160x120", "Preview 120x160"][photos])
        self.assertEqual(run.call("permissions")["waiting"], [])

    def check_preview(self, run, dusk):
        # Sample the sky, away from the sun, in the rendered image view.
        def rendered():
            r, g, b = pixel(run.call("shot", {"scale": 1})["data"], 190, 470)
            return b > r + 35 and (g < 100 if dusk else g > 160)
        until(rendered)

    def test_scope_filters_permission_changes_and_revoked_asset(self):
        run = self.start()
        self.observe(run, 0, 0, 0)
        self.permission(run, "photos-add", "granted")
        self.permission(run, "calendar", "limited")
        self.permission(run, "contacts", "limited")
        self.observe(run, 1, 0, 0)
        self.permission(run, "photos", "limited")
        self.observe(run, 1, 0, 1)
        self.check_preview(run, dusk=False)
        for service in ("contacts", "calendar", "photos"):
            self.permission(run, service, "granted")
        self.observe(run, 2, 2, 2)
        self.check_preview(run, dusk=True)
        self.assertTrue(run.tap("cancel")["dispatched"])
        self.labels(run, image="Cancelled")
        self.assertTrue(run.tap("load")["dispatched"])
        self.labels(run, image="Preview 120x160")
        # A cached second asset may no longer deliver pixels after narrowing.
        self.permission(run, "photos", "limited")
        self.assertTrue(run.tap("load")["dispatched"])
        self.labels(run, image="Denied")
        self.observe(run, 2, 2, 1)
        for service in ("contacts", "calendar", "photos"):
            self.permission(run, service, "denied")
        self.assertTrue(run.tap("load")["dispatched"])
        self.labels(run, image="Denied")
        self.observe(run, 0, 0, 0)

    def test_no_implicit_opt_in_or_driver_payloads(self):
        args = self.inspect("sample-libraries")
        for fields in (dict(sample_libraries=None), dict(offline=True, sample_libraries="yes")):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(args, **fields), ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        disabled = self.start(False)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            disabled.call("sample_libraries")
        active = self.start()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            active.call("sample_libraries", {"contacts": []})
        ticket = self.client.reserve()
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            active.call("sample_libraries", {}, ticket)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.client.manage("cancel", ticket=ticket)
        self.observe(active, 0, 0, 0)
        self.permission(active, "contacts", "granted")
        for role in ("observer", "driver"):
            auth = active.manage("grant", args={"role": role})["auth"]
            peer = Run(Client(CLI, auth), active.target, self.root)
            try:
                if role == "observer":
                    with self.assertRaisesRegex(EngineError, "^denied$"):
                        peer.call("sample_libraries")
                else:
                    self.assertEqual(peer.call("sample_libraries")["contacts"], 2)
            finally:
                peer.disconnect()
        self.assertEqual(node(disabled.call("tree"), "title")["label"], "Samples unavailable")


if __name__ == "__main__":
    unittest.main(verbosity=2)
