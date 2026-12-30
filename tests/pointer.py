"""Phone contacts driven one frame at a time through the public control protocol."""
from contextlib import ExitStack
import json
import secrets
import time
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, center, node, until


def contact(run, identifier):
    tree = run.call("tree")
    x, y = center(node(tree, identifier))
    return dict(pointer_id=secrets.token_hex(16), revision=tree["geometry"]["revision"], x=x, y=y)


def label(run, identifier="delayed"):
    return node(run.call("tree"), identifier)["label"]


def frame(point, phase, **changes):
    args = dict(point, phase=phase)
    if phase == "begin":
        args["tap_count"] = 1
    return dict(args, **changes)


class Contacts(EngineCase):
    def start(self, mode="input"):
        args = dict(self.inspect(mode), offline=True, history=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertIn("pointer", run.call("hello")["commands"])
        return run

    def send(self, run, point, phase, ticket=None, **changes):
        args = frame(point, phase, **changes)
        ticket = ticket or run.client.reserve()
        result = run.call("pointer", args, ticket)
        self.assertIs(result["dispatched"], True)
        self.assertGreater(result["sequence"], 0)
        return ticket

    def reject(self, run, args, error="invalid_request", ticket=None):
        with self.assertRaisesRegex(EngineError, "^" + error + "$"):
            run.call("pointer", args, ticket if ticket is not None else run.client.reserve())

    def canceled(self, run, point):
        # Observe touchesCancelled before sending any new pointer frame.
        until(lambda: label(run) == "canceled", timeout=3)
        self.reject(run, frame(point, "end"))
        self.assertEqual(label(run), "canceled")
        fresh = contact(run, "delayed")
        self.send(run, fresh, "begin")
        self.assertEqual(label(run), "began")
        self.send(run, fresh, "end")
        self.assertEqual(label(run), "ended")


class Pointer(Contacts):
    def test_bad_frames_never_start_or_finish_a_contact(self):
        run = self.start()
        point = contact(run, "delayed")
        begin = frame(point, "begin")
        self.reject(run, begin, ticket="")
        for key in ("phase", "pointer_id", "revision", "tap_count"):
            with self.subTest(missing=key):
                self.reject(run, {k: v for k, v in begin.items() if k != key})
        for value in (None, 1, "", "a"*31, "a"*33, "A"*32, "g"*32):
            with self.subTest(pointer_id=value):
                self.reject(run, dict(begin, pointer_id=value))
        for value in (None, "1", True, 0, 3, 1.5):
            with self.subTest(tap_count=value):
                self.reject(run, dict(begin, tap_count=value))
        for change in (dict(phase="press"), dict(revision=True), dict(extra=1)):
            self.reject(run, dict(begin, **change))
        for phase in ("move", "end", "cancel"):
            self.reject(run, frame(point, phase))
        self.reject(run, dict(begin, revision=point["revision"] + 1), "stale_geometry")
        self.reject(run, dict(begin, x=run.call("geometry")["geometry"]["width"]), "outside_surface")
        self.assertEqual(label(run), "idle")
        self.send(run, point, "begin")
        for phase in ("move", "end", "cancel"):
            self.reject(run, frame(point, phase, tap_count=1))
            self.reject(run, frame(point, phase, pointer_id=secrets.token_hex(16)))
            self.assertEqual(label(run), "began")
        self.send(run, point, "cancel")
        self.canceled(run, point)

    def test_scroll_moves_before_lift_and_allows_live_capture(self):
        run = self.start()
        point = contact(run, "scroll")
        y = point["y"]
        self.assertEqual(label(run, "scroll-state"), "top")
        self.send(run, point, "begin", y=y + 82)
        for offset in (60, 24, -12, -46):
            self.send(run, point, "move", y=y + offset)
        until(lambda: label(run, "scroll-state") == "scrolled", timeout=2)
        shot = run.call("shot", {"scale": 1})
        self.assertEqual(shot["geometry"]["revision"], point["revision"])
        self.assertTrue(shot["data"].startswith(b"\x89PNG\r\n\x1a\n"))
        self.send(run, point, "move", y=y - 68)
        self.send(run, point, "end", y=y - 80)
        self.assertEqual(label(run, "scroll-state"), "scrolled")
        self.reject(run, frame(point, "move"))

    def test_frame_receipts_never_repeat_activation_or_resurrect_a_contact(self):
        run = self.start("normal")
        point = contact(run, "increment")
        begin = self.send(run, point, "begin")
        self.assertEqual(label(run, "count"), "0")
        self.assertEqual(run.call("pointer", frame(point, "begin"), begin)["state"], "complete")
        self.reject(run, frame(point, "cancel"), "conflict", begin)
        self.send(run, point, "move", x=point["x"] + 1)
        self.assertEqual(label(run, "count"), "0")
        end = self.send(run, point, "end")
        self.assertEqual(label(run, "count"), "1")
        run.disconnect()
        for phase, ticket in (("begin", begin), ("end", end)):
            receipt = self.client.manage("operation", ticket=ticket)
            self.assertEqual(receipt["state"], "complete")
            self.assertEqual(run.call("pointer", frame(point, phase), ticket)["state"], "complete")
            self.assertNotIn(point["pointer_id"], json.dumps(receipt))
        self.assertNotIn(point["pointer_id"], json.dumps(run.manage("history")))
        self.reject(run, frame(point, "end"))
        fresh = contact(run, "increment")
        self.send(run, fresh, "begin")
        self.send(run, fresh, "cancel")
        self.assertEqual(label(run, "count"), "1")
        self.assertTrue(run.tap("increment")["dispatched"])
        self.assertEqual(label(run, "count"), "2")

    def test_two_contacts_with_tap_counts_reach_the_double_tap_recognizer(self):
        run = self.start()
        points = [contact(run, "gestures") for _ in range(2)]
        # Reserve before the first tap so no management call consumes the
        # recognizer's inter-tap interval.
        tickets = [self.client.reserve() for _ in range(4)]
        for i, point in enumerate(points):
            self.send(run, point, "begin", tickets[2*i], tap_count=i+1)
            self.send(run, point, "end", tickets[2*i+1])
        until(lambda: label(run, "gestures") == "double 1", timeout=3)

    def test_owner_is_a_channel_even_when_credentials_are_shared(self):
        run = self.start()
        point = contact(run, "delayed")
        with ExitStack() as peers:
            def peer(role=None):
                client = self.client if role is None else Client(CLI, run.manage("grant", args={"role": role})["auth"])
                other = Run(client, run.target, self.root)
                peers.callback(other.disconnect)
                self.assertEqual(label(other), "idle")
                return other

            observer, driver, same = peer("observer"), peer("driver"), peer()
            self.reject(observer, frame(point, "begin"), "denied")
            begin = self.send(run, point, "begin")
            self.assertEqual(label(observer), "began")
            # Replaying a receipt on another bridge cannot transfer ownership.
            self.assertEqual(same.call("pointer", frame(point, "begin"), begin)["state"], "complete")
            for other in (same, driver):
                self.reject(other, frame(point, "begin", pointer_id=secrets.token_hex(16)), "conflict")
                for phase in ("move", "end", "cancel"):
                    self.reject(other, frame(point, phase))
                with self.assertRaisesRegex(EngineError, "^conflict$"):
                    other.tap("plain")
            self.reject(run, frame(point, "begin"), "conflict")
        # Closing both failed contenders must leave the original contact live.
        self.assertEqual(label(run), "began")
        x, y = center(node(run.call("tree"), "plain"))
        self.send(run, point, "move", x=x, y=y)
        self.send(run, point, "end", x=x, y=y)
        self.assertEqual(label(run), "ended")
        self.assertFalse(run.call("look")["keyboardUp"])

    def test_same_id_is_independent_on_two_phones(self):
        left, right = self.start(), self.start()
        a = contact(left, "delayed")
        b = dict(contact(right, "delayed"), pointer_id=a["pointer_id"])
        self.send(left, a, "begin")
        self.send(right, b, "begin")
        self.send(left, a, "cancel")
        self.assertEqual(label(left), "canceled")
        self.assertEqual(label(right), "began")
        self.send(right, b, "end")
        self.assertEqual(label(right), "ended")
        self.assertEqual(label(left), "canceled")

    def test_control_eof_and_bridge_exit_cancel_before_idle_expiry(self):
        run = self.start()
        for abrupt in (False, True):
            with self.subTest(abrupt=abrupt):
                point = contact(run, "delayed")
                self.send(run, point, "begin")
                self.assertEqual(label(run), "began")
                lost = time.monotonic()
                if abrupt:
                    # Only the direct control subprocess created by Run.
                    run.proc.kill()
                run.disconnect()
                until(lambda: label(run) == "canceled", timeout=3)
                self.assertLess(time.monotonic() - lost, 3)
                self.canceled(run, point)

    def test_rotation_and_background_cancel_without_a_new_pointer_frame(self):
        run = self.start()
        point = contact(run, "delayed")
        self.send(run, point, "begin")
        self.assertEqual(label(run), "began")
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("geometry")["geometry"]["width"] == 874, timeout=3)
        self.assertEqual(label(run), "canceled")
        run.call("rotate", {"orientation": "portrait"}, self.client.reserve())
        until(lambda: run.call("geometry")["geometry"]["width"] == 402, timeout=3)
        current = run.call("geometry")["geometry"]["revision"]
        self.assertNotEqual(current, point["revision"])
        self.canceled(run, dict(point, revision=current))

        point = contact(run, "delayed")
        self.send(run, point, "begin")
        self.assertEqual(label(run), "began")
        run.call("app_state", {"value": "background"}, self.client.reserve())
        self.assertEqual(run.call("lifecycle")["state"], "background")
        self.assertEqual([n["id"] for n in run.call("tree")["nodes"]], ["appsim.home.app"])
        run.call("app_state", {"value": "foreground"}, self.client.reserve())
        self.canceled(run, point)

    def test_bad_geometry_during_contact_cancels_instead_of_lifting(self):
        run = self.start()
        for reason in ("outside_surface", "stale_geometry"):
            with self.subTest(reason=reason):
                point = contact(run, "delayed")
                self.send(run, point, "begin")
                self.assertEqual(label(run), "began")
                bad = frame(point, "move")
                if reason == "outside_surface":
                    bad["x"] = run.call("geometry")["geometry"]["width"] + 1
                else:
                    bad["revision"] += 1
                self.reject(run, bad, reason)
                self.canceled(run, point)


class PointerDeadlines(Contacts):
    @staticmethod
    def wait_until(instant):
        time.sleep(max(0, instant - time.monotonic()))

    def observe_expiry(self, run, point, deadline):
        # No rejected mutation or new contact should be needed to wake the
        # timer. The label is set only by the fixture's UIKit callbacks.
        self.wait_until(deadline - .6)
        self.assertEqual(label(run), "began")
        until(lambda: label(run) == "canceled", timeout=2.5)
        observed = time.monotonic()
        self.assertGreaterEqual(observed, deadline - .04)
        self.assertLess(observed, deadline + 1.8)
        self.canceled(run, point)
        return observed

    def test_idle_is_renewed_by_a_stationary_move_but_not_a_replay(self):
        run = self.start()
        point = contact(run, "delayed")
        self.send(run, point, "begin")
        self.assertEqual(label(run), "began")
        time.sleep(2)
        ticket = self.client.reserve()
        moved = time.monotonic()
        self.send(run, point, "move", ticket)
        self.wait_until(moved + 2.5)
        self.assertEqual(run.call("pointer", frame(point, "move"), ticket)["state"], "complete")
        self.observe_expiry(run, point, moved + 5)

    def test_live_moves_cannot_extend_the_absolute_minute(self):
        run = self.start()
        point = contact(run, "delayed")
        ticket = self.client.reserve()
        start = time.monotonic()
        self.send(run, point, "begin", ticket)
        for second in range(2, 60, 2):
            self.wait_until(start + second)
            if second % 10 == 0:
                run.manage("renew", ticket=self.client.reserve())
            self.assertEqual(label(run), "began")
            last = time.monotonic()
            self.send(run, point, "move", x=point["x"] + (second % 4))
        observed = self.observe_expiry(run, point, start + 60)
        self.assertLess(observed - last, 5, "idle expiry cannot prove the absolute limit")


if __name__ == "__main__":
    unittest.main(verbosity=2)
