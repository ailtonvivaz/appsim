"""Exercise held space and delete on actual editors using a single contact."""
import json
import time
import unittest

from lifecycle import EngineError, node, until
from pointer import Contacts, contact, label
from visual_pairs import decode


KEY = "appsim.keyboard."


def record(run):
    return json.loads(node(run.call("tree"), "metrics")["value"])


def replace(run, text):
    command = dict(text=text, revision=run.call("geometry")["geometry"]["revision"])
    assert run.call("fill", command, run.client.reserve())["dispatched"]


def units(text):
    return len(text.encode("utf-16-le")) // 2


def painted(run, token):
    # Detect contrast inside the key, excluding the shadow and rounded corners.
    key = node(run.call("tree"), KEY + token)
    x, y, w, h = key["frame"]
    shot = run.call("shot", {"scale": 1})
    width, height = [shot["geometry"][k] for k in ("width", "height")]
    _, rows = decode(shot["data"], width, height, "srgb")
    values = [row[4*i] for j, row in enumerate(rows) if y + 8 <= j < y + h - 8
              for i in range(x + 6, x + w - 6)]
    return max(values) - min(values) > 80


class KeyHold(Contacts):
    def begin(self, run, token):
        point = contact(run, KEY + token)
        self.send(run, point, "begin")
        return point

    def test_caret_moves_in_composed_characters_and_taps_insert_once(self):
        run = self.start("fill")
        run.tap("partial")
        first, emoji, accent = "A", "👩🏽‍💻", "e\u0301"
        text = first + emoji + accent + "b"
        replace(run, text)
        before = record(run)
        self.assertEqual(before["selection"], [units(text), 0])
        self.assertTrue(painted(run, "w"))
        point = self.begin(run, "space")
        time.sleep(.6)
        self.assertFalse(painted(run, "w"))
        for offset, prefix in ((-14, text[:-1]), (-27, first + emoji), (-40, first),
                               (-25, first + emoji), (-13, text[:-1]), (0, text),
                               (-25, first + emoji)):
            self.send(run, point, "move", x=point["x"] + offset)
            current = record(run)
            self.assertEqual(current["selection"], [units(prefix), 0])
            for key in ("checks", "changes", "content", "inserts", "deletes"):
                self.assertEqual(current[key], before[key])
        self.send(run, point, "end", x=point["x"] - 25)
        self.assertTrue(painted(run, "w"))
        self.assertTrue(run.tap(KEY + "space")["dispatched"])
        self.assertEqual(record(run)["content"], first + emoji + " " + accent + "b")
        self.assertTrue(run.tap(KEY + "delete")["dispatched"])
        self.assertEqual(record(run)["content"], text)

    def test_repeat_keeps_the_suffix_and_recomputes_word_shift_after_release(self):
        run = self.start("editing")
        run.tap("name")
        replace(run, "Pao")
        space = self.begin(run, "space")
        time.sleep(.6)
        self.send(run, space, "move", x=space["x"] - 17)
        self.send(run, space, "end", x=space["x"] - 17)
        for token in "ul":
            self.assertTrue(run.tap(KEY + token)["dispatched"])
        self.assertEqual(label(run, "echo"), "Paulo")
        point = self.begin(run, "delete")
        until(lambda: label(run, "echo") == "o", timeout=2)
        self.send(run, point, "end")
        self.assertEqual(node(run.call("tree"), KEY + "p")["label"], "P")
        for token in "paul":
            self.assertTrue(run.tap(KEY + token)["dispatched"])
        self.assertEqual(label(run, "echo"), "Paulo")

    def test_delete_stops_at_the_beginning_and_respects_the_delegate(self):
        run = self.start("fill")
        for action, checks, deletes, value in (("partial", 2, 2, "b"), ("veto", 1, 0, "a📦b"),
                                               ("check_range", 1, 0, "a📦b")):
            with self.subTest(action=action):
                run.tap(action)
                self.assertEqual(record(run)["selection"], [1, 2])
                point = self.begin(run, "delete")
                until(lambda: record(run)["checks"] >= checks, timeout=2)
                time.sleep(.35)
                self.send(run, point, "end")
                after = record(run)
                self.assertEqual(after["checks"], checks)
                self.assertEqual(after["deletes"], deletes)
                self.assertEqual(after["changes"], deletes)
                self.assertEqual(after["content"], value)

    def test_switching_responders_cannot_redirect_a_held_delete(self):
        run = self.start("fill")
        run.tap("check_focus")
        point = self.begin(run, "delete")
        until(lambda: record(run)["focus"] == "receiver", timeout=2)
        time.sleep(.35)
        with self.assertRaisesRegex(EngineError, "^(invalid_request|no_surface)$"):
            self.send(run, point, "end")
        state = record(run)
        self.assertEqual(state["checks"], 1)
        self.assertEqual(state["deletes"], 0)
        self.assertEqual(state["receiverEvents"], 0)
        self.assertEqual(state["content"], "a📦b")

    def test_repetition_stops_on_cancel_and_disconnection(self):
        run = self.start("input")
        run.tap("plain")
        for disconnected in (False, True):
            text = "abcdefgh" * 6
            replace(run, text)
            point = self.begin(run, "delete")
            until(lambda: len(label(run, "mirror")) < len(text) - 2, timeout=2)
            if disconnected:
                run.disconnect()
                time.sleep(.3)
            else:
                self.send(run, point, "cancel")
            after = label(run, "mirror")
            self.assertGreater(len(after), 8)
            self.assertTrue(text.startswith(after))
            time.sleep(.4)
            self.assertEqual(label(run, "mirror"), after)
            self.assertTrue(run.tap(KEY + "x")["dispatched"])
            self.assertEqual(label(run, "mirror"), after + "x")


if __name__ == "__main__":
    unittest.main(verbosity=2)
