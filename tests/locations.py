"""Observe simulated Core Location callbacks in a disposable offline app."""

import unittest

from lifecycle import EngineCase, node, until


A = (10.25, -20.5)
B = (-11.5, 22.25)
C = (12.75, 23.5)
D = (-14.25, -24.75)


class Locations(EngineCase):
    def start(self):
        args = dict(self.inspect("location"), offline=True)
        self.app = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertTrue(self.app.call("hello")["offline"])
        self.assertEqual(self.label("action"), "Ready")
        self.actions = 0
        self.permission("granted")

    def label(self, identifier):
        return node(self.app.call("tree"), identifier)["label"]

    def permission(self, value):
        args = {"name": "location", "value": value}
        self.assertTrue(self.app.call("permission", args, self.client.reserve())["dispatched"])
        self.assertEqual(self.app.call("permissions")["states"]["location"], value)

    def inject(self, point):
        args = {"lat": point[0], "lon": point[1]}
        self.assertTrue(self.app.call("location", args, self.client.reserve())["dispatched"])

    def press(self, button):
        self.assertTrue(self.app.tap(button)["dispatched"])
        self.actions += 1
        # The app acknowledges each operation after the manager's main queue
        # work, including a request that correctly has no result yet.
        until(lambda: self.label("action") == f"{button} {self.actions}")

    def events(self, *expected):
        labels = [event if isinstance(event, str) else "%.2f %.2f" % event for event in expected]
        self.assertEqual(self.label("events"), " | ".join(labels) or "None")

    def deliveries(self):
        self.assertTrue(self.app.call("settle", {"quiet_ms": 200})["stable"])
        updates, failures = map(int, self.label("deliveries").split())
        return updates, failures

    def revoked_watch(self):
        self.start()
        self.press("watch")
        self.inject(A)
        self.events(A)
        self.assertEqual(self.deliveries(), (1, 0))
        self.permission("denied")
        updates, failures = self.deliveries()
        self.assertEqual(updates, 1)
        self.assertIn(failures, (0, 1))
        before = (A, "Denied") if failures else (A,)
        self.events(*before)
        return failures, before

    def test_revoked_watch_ignores_denied_fixes_then_resumes_on_next_fix(self):
        failures, before = self.revoked_watch()
        for point in (B, C):
            self.inject(point)
            self.assertEqual(self.deliveries(), (1, failures))
        self.permission("granted")
        # Restoring authorization must not replay a fix supplied while denied.
        self.assertEqual(self.deliveries(), (1, failures))
        self.inject(D)
        self.assertEqual(self.deliveries(), (2, failures))
        self.events(*before, D)
        self.press("stop")
        self.inject(A)
        self.assertEqual(self.deliveries(), (2, failures))

    def test_stop_while_denied_prevents_watch_recovery(self):
        failures, before = self.revoked_watch()
        self.press("stop")
        self.inject(B)
        self.permission("granted")
        self.inject(C)
        self.assertEqual(self.deliveries(), (1, failures))
        self.events(*before)

    def test_request_before_first_fix_delivers_only_once(self):
        self.start()
        self.press("request")
        self.events()
        self.inject(A)
        self.events(A)
        self.inject(B)
        self.events(A)
        self.press("request")
        self.events(A, B)

    def test_watch_stop_denial_and_recovery(self):
        self.start()
        self.inject(A)
        self.press("watch")
        self.events(A)
        self.inject(B)
        self.events(A, B)
        self.press("stop")
        self.inject(C)
        self.events(A, B)
        self.permission("denied")
        self.press("request")
        self.events(A, B, "Denied")
        self.permission("granted")
        self.press("request")
        self.events(A, B, "Denied", C)

    def test_pending_request_ends_on_denial_or_stop(self):
        self.start()
        self.press("request")
        self.permission("denied")
        self.events("Denied")
        self.permission("granted")
        self.press("request")
        self.press("stop")
        self.inject(A)
        self.events("Denied")
        self.press("request")
        self.events("Denied", A)

    def test_watch_replaces_pending_request_without_duplicate_fix(self):
        self.start()
        self.press("request")
        self.press("watch")
        self.inject(A)
        self.events(A)
        self.inject(B)
        self.events(A, B)


if __name__ == "__main__":
    unittest.main(verbosity=2)
