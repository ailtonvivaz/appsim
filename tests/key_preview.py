"""Check live key previews and editing through a single phone contact."""
import unittest

from lifecycle import node, until
from pointer import Contacts, contact, label
from visual_pairs import decode


KEY = "appsim.keyboard."


def shot(run):
    return run.call("shot", {"scale": 1})


def patch(image, key, base=False):
    """Sample the neutral key colors above the key or inside its original face."""
    width, height = [image["geometry"][k] for k in ("width", "height")]
    _, rows = decode(image["data"], width, height, "srgb")
    x, y, w, h = key["frame"]
    if base:
        left, right, top, bottom = x + 6, x + w - 6, y + 9, y + h - 9
    else:
        # At a screen edge the enlarged letter needs room on both sides.
        center = max(32, min(width - 32, round(x + w / 2)))
        left, right = center - 20, center + 20
        top, bottom = (y - 53, y - 14) if width < height else (y - 44, y - 12)
    return [bytes(row[4*left:4*right:4]) for j, row in enumerate(rows) if top <= j < bottom]


class KeyPreview(Contacts):
    def launch_field(self, field="plain"):
        run = self.start()
        run.call("appearance", {"value": "light"}, self.client.reserve())
        self.assertTrue(run.tap(field)["dispatched"])
        until(lambda: run.call("look")["keyboardUp"], timeout=3)
        self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
        return run

    def assert_preview(self, image, key, dark=False):
        area = patch(image, key)
        # Require ink and a high-contrast backdrop on both sides. A clipped
        # letter, an unpainted bubble or a dimmed original key is insufficient.
        ink = [(x, y) for y, row in enumerate(area) for x, value in enumerate(row)
               if (value > 190 if dark else value < 80)]
        self.assertGreater(len(ink), 50)
        xs, ys = zip(*ink)
        self.assertGreater(max(ys) - min(ys), 16)
        self.assertAlmostEqual((min(xs) + max(xs)) / 2, 20, delta=4)
        edges = [row[x] for row in area[5:-5] for x in (1, -2)]
        self.assertTrue(max(edges) < 125 if dark else min(edges) > 225)

    def preview_frame(self, run, key, baseline):
        # A contact receipt acknowledges dispatch. Core Animation may still
        # return the preceding frame. Keep the contact in its current phase
        # until this patch changes, then require the full glyph and backdrop.
        observed = None

        def changed():
            nonlocal observed
            observed = shot(run)
            return patch(observed, key) != baseline

        until(changed, timeout=1)
        return observed

    def test_both_edges_and_shift_commit_on_release_only(self):
        run = self.launch_field()
        for letter, before, after in (("q", "empty", "q"), ("P", "q", "qP")):
            dark = letter.isupper()
            if dark:
                run.call("appearance", {"value": "dark"}, self.client.reserve())
                self.assertTrue(run.tap(KEY + "shift")["dispatched"])
                self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
            identifier = KEY + letter.lower()
            tree = run.call("tree")
            key = node(tree, identifier)
            self.assertEqual(key["label"], letter)
            baseline = patch(shot(run), key)
            point = contact(run, identifier)
            self.send(run, point, "begin")
            live = self.preview_frame(run, key, baseline)
            pressed = run.call("tree")
            self.send(run, point, "end")
            self.assertEqual(node(pressed, "mirror")["label"], before)
            self.assertEqual(len(pressed["nodes"]), len(tree["nodes"]))
            self.assertFalse(node(pressed, identifier).get("value"))
            self.assertEqual(label(run, "mirror"), after)
            self.assert_preview(live, key, dark)
            until(lambda: patch(shot(run), key) == baseline, timeout=1)

    def test_exit_reentry_cancel_disconnect_and_rotation(self):
        run = self.launch_field()
        key = node(run.call("tree"), KEY + "h")
        baseline = patch(shot(run), key)
        point = contact(run, KEY + "h")
        self.send(run, point, "begin")
        initial = self.preview_frame(run, key, baseline)
        self.assert_preview(initial, key)
        self.send(run, point, "move", x=point["x"] + 78)
        until(lambda: patch(shot(run), key) == baseline, timeout=1)
        self.send(run, point, "move")
        inside = self.preview_frame(run, key, baseline)
        self.send(run, point, "cancel")
        self.assert_preview(inside, key)
        self.assertEqual(patch(inside, key), patch(initial, key))
        until(lambda: patch(shot(run), key) == baseline, timeout=1)
        point = contact(run, KEY + "h")
        self.send(run, point, "begin")
        held = self.preview_frame(run, key, baseline)
        run.disconnect()
        self.assert_preview(held, key)
        until(lambda: patch(shot(run), key) == baseline, timeout=3)
        self.send(run, contact(run, KEY + "h"), "begin")
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        until(lambda: run.call("geometry")["geometry"]["width"] > 800, timeout=3)
        self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
        key = node(run.call("tree"), KEY + "h")
        rotated = patch(shot(run), key)
        point = contact(run, KEY + "h")
        self.send(run, point, "begin")
        held = self.preview_frame(run, key, rotated)
        self.send(run, point, "cancel")
        self.assert_preview(held, key)
        until(lambda: patch(shot(run), key) == rotated, timeout=1)
        self.assertEqual(label(run, "mirror"), "empty")

    def test_accent_strip_replaces_the_preview_and_commits_once(self):
        run = self.launch_field()
        key = node(run.call("tree"), KEY + "e")
        point = contact(run, KEY + "e")
        self.send(run, point, "begin")
        # Defer PNG decoding so it cannot consume the long-press interval.
        held = shot(run)
        until(lambda: node(run.call("tree"), KEY + "e").get("value") == "e", timeout=2)
        x = point["x"] + 40
        self.send(run, point, "move", x=x)
        until(lambda: node(run.call("tree"), KEY + "e").get("value") == "é", timeout=2)
        choices = shot(run)
        self.assertEqual(label(run, "mirror"), "empty")
        self.send(run, point, "end", x=x)
        self.assertEqual(label(run, "mirror"), "é")
        self.assert_preview(held, key)
        # The extended key covers the small letter until choices take over.
        # A remaining preview behind the strip would still obscure the base.
        self.assertGreater(min(map(min, patch(held, key, base=True))), 220)
        self.assertLess(min(map(min, patch(choices, key, base=True))), 130)

    def test_secure_field_never_displays_a_character_preview(self):
        run = self.launch_field("secret")
        key = node(run.call("tree"), KEY + "p")
        before = patch(shot(run), key)
        point = contact(run, KEY + "p")
        self.send(run, point, "begin")
        held = shot(run)
        pressed = run.call("tree")
        self.send(run, point, "end")
        self.assertTrue(before == patch(held, key))
        self.assertFalse(node(pressed, KEY + "p").get("value"))
        self.assertEqual(node(pressed, "length")["label"], "0")
        self.assertEqual(label(run, "length"), "1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
