"""Measure SwiftUI inputs, custom labels and automatic vs explicit toolbar styles."""
import unittest

from lifecycle import EngineCase, node, until
from visual_pairs import decode


def ink_span(lines, x, width, *, white=False, threshold=175):
    """Include edge antialiasing, but exclude the surrounding shape."""
    ys = []
    for y, row in enumerate(lines[1:-1], 1):
        red = row[x * 4:(x + width) * 4:4]
        if (max(red) > threshold if white else min(red) < threshold):
            ys.append(y)
    return (ys[0], ys[-1] + 1) if ys else None


def title_pixels(lines, frame):
    """Count foreground and saturated fills inside the actual toolbar item."""
    x, y, w, h = (3 * value for value in frame)
    dark = light = blue = green = 0
    for row in lines[y + 12:y + h - 12]:
        for i in range(x + 24, x + w - 24):
            r, g, b = row[4 * i:4 * i + 3]
            dark += max(r, g, b) < 107
            light += min(r, g, b) > 225
            blue += r < 80 and b > 190 and b - g > 60
            green += g > max(r, b) + 48
    return dark, light, blue, green


class ActionRows(EngineCase):
    def check_actions(self, profile, width, height, top):
        args = dict(self.inspect("action-rows"), profile=profile, offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()

        def capture(identifier):
            until(lambda: any(n.get("id") == identifier for n in run.call("tree")["nodes"]))
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            tree = run.call("tree")
            shot = run.call("shot", {"scale": 3})
            self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
            _, scanlines = decode(shot["data"], width * 3, height * 3, "srgb")
            return tree, list(scanlines)

        # Pixel spans relative to the integral accessibility frame, from
        # the same fixture on a 3x phone. Check ink and geometry separately.
        tree, lines = capture("apply")
        for identifier, inset, expected in [("subject", 161, (15, 62)), ("author", 213, (17, 54))]:
            y = top + inset
            self.assertEqual(node(tree, identifier)["frame"], [36, y, width - 72, 22])
            self.assertEqual(ink_span(lines[y * 3:(y + 22) * 3], 108, 420, threshold=220), expected)

        for identifier, y, image, text in [
            ("apply", 250, (53, 107), (60, 108)),
            ("offset", 588, (57, 125), (72, 111)),
        ]:
            y += top
            self.assertEqual(node(tree, identifier)["frame"], [16, y, width - 32, 52])
            row = lines[y * 3:(y + 52) * 3]
            self.assertEqual(ink_span(row, 83, 115), image)
            self.assertEqual(ink_span(row, 225, 270), text)

        for identifier, y, h, split, icon, title in [
            ("bookmark", 360, 74, -75, (78, 146), (94, 131)),
            ("send", 434, 80, -75, (89, 155), (103, 141)),
            ("share", 514, 74, -35, (80, 151), (94, 132)),
        ]:
            y += top
            self.assertEqual(node(tree, identifier)["frame"], [16, y, width - 32, h])
            # Each shape is inset by 15 points. Keep a 2-point inner margin.
            row = lines[(y + 17) * 3:(y + h - 17) * 3]
            boundary = width * 3 // 2 + split
            for start, length, expected in ((boundary - 170, 170, icon), (boundary, 320, title)):
                span = ink_span(row, start, length, white=True, threshold=200)
                self.assertIsNotNone(span, identifier)
                self.assertEqual(tuple(p + 51 for p in span), expected, identifier)

        self.assertTrue(run.tap("share")["dispatched"])
        until(lambda: node(run.call("tree"), "actions")["label"] == "Count, 1")
        for identifier in ("apply", "bookmark", "send"):
            self.assertTrue(run.tap(identifier)["dispatched"])
            modal, pixels = capture("save")
            black, white, blue, green = title_pixels(pixels, node(modal, "save")["frame"])
            if identifier == "apply":
                self.assertGreater(black, 1000)
                self.assertLess(blue + green, 300)
                for appearance in ("dark", "light"):
                    result = run.call("appearance", {"value": appearance}, self.client.reserve())
                    self.assertTrue(result["dispatched"])
                    modal, pixels = capture("save")
                    black, white, blue, green = title_pixels(pixels, node(modal, "save")["frame"])
                    self.assertLess(blue + green, 300)
                    if appearance == "dark":
                        self.assertGreater(white, 900)
                    else:
                        self.assertGreater(black, 1000)
            elif identifier == "bookmark":
                self.assertGreater(blue, 6000)
                self.assertGreater(white, 500)
            else:
                self.assertGreater(green, 6000)
                self.assertGreater(white, 500)
            commit = identifier == "send"
            self.assertTrue(run.tap("save" if commit else "dismiss")["dispatched"])
            tree, _ = capture("actions")
            self.assertEqual(node(tree, "actions")["label"], "Count, 2" if commit else "Count, 1")

        # A fitting correction must preserve focus and input after dismissal.
        self.assertTrue(run.tap("subject")["dispatched"])
        until(lambda: run.call("look")["keyboardUp"])
        args = dict(text="Notes", revision=run.call("tree")["geometry"]["revision"])
        self.assertTrue(run.call("type", args, self.client.reserve())["dispatched"])
        until(lambda: node(run.call("tree"), "subject").get("value") == "Notes")

    def test_standard_profile(self):
        self.check_actions("iphone-17-pro", 402, 874, 62)

    def test_smaller_profile(self):
        self.check_actions("iphone-15-pro", 393, 852, 59)


if __name__ == "__main__":
    unittest.main(verbosity=2)
