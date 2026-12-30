"""Phone reference for wrapped SwiftUI rows, fixed frames and section text."""
import unittest

from lifecycle import EngineCase, node, until
from visual_pairs import decode


def ink(lines, x, width):
    # Keep saturated blue and black text, but skip separators and the
    # cell edges. Retain every separate line so clipping is detectable.
    active = [i for i, line in enumerate(lines[1:-1], 1)
              if min(line[4 * x:4 * (x + width):4]) < 175]
    spans = []
    for i in active:
        if spans and i - spans[-1][1] <= 2:
            spans[-1] = (spans[-1][0], i + 1)
        else:
            spans.append((i, i + 1))
    return spans


class LineRows(EngineCase):
    def check_layout(self, profile, width, height, top):
        args = dict(self.inspect("line-rows"), profile=profile, language="en-US", offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()

        def read():
            return run.call("tree")

        until(lambda: any(item.get("id") == "insets" for item in read()["nodes"]))
        for state in ("original", "expanded", "collapsed"):
            expanded = state == "expanded"
            if state != "original":
                self.assertTrue(run.tap("expand")["dispatched"])
                until(lambda: ("Third line" in node(read(), "recording")["label"]) == expanded)
            self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
            tree = read()
            self.assertFalse(tree["partial"])
            shot = run.call("shot", {"scale": 3})
            self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
            _, scanlines = decode(shot["data"], width * 3, height * 3, "srgb")
            pixels = list(scanlines)

            # Measured on iOS 27.3. Heights, half-open ink ranges and
            # the additional line advance are all in physical pixels.
            extra = 66 if expanded else 0
            normal = [(56, 95), (122, 161)]
            items = [
                ("map", 217, normal, (77, 140)),
                ("expand", 156, [(59, 98)], None),
                (None, 89, [(32, 61)], None),
                (None, 121, [(40, 80)], None),
                ("recording", 217 + extra, normal + ([(188, 227)] if expanded else []),
                 (75 + extra // 2, 143 + extra // 2)),
                ("fixed", 342, [(119, 158), (185, 224)], (142, 201)),
                (None, 137, [(32, 61), (80, 110)], None),
                (None, 121, [(43, 88)], None),
                ("insets", 232, [(62, 101), (128, 167)], (83, 146)),
                (None, 185, [(32, 61), (80, 110), (128, 157)], None),
            ]
            y = top * 3 + 439
            for name, size, text, image in items:
                with self.subTest(profile=profile, state=state, row=name, y=y):
                    if name:
                        frame = node(tree, name)["frame"]
                        self.assertEqual(frame, [16, round(y / 3), width - 32, round(size / 3)])
                    lines = pixels[y:y + size]
                    self.assertEqual(ink(lines, 220 if image else 97, 510), text)
                    if image:
                        self.assertEqual(ink(lines, 84, 108), [image])
                y += size

    def test_default(self):
        self.check_layout("iphone-17-pro", 402, 874, 62)

    def test_smaller(self):
        self.check_layout("iphone-15-pro", 393, 852, 59)


if __name__ == "__main__":
    unittest.main(verbosity=2)
