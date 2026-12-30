"""Check line boxes, baseline constraints and actual ink on the 3x grid."""
import unittest

from lifecycle import EngineCase, node
from visual_pairs import decode

# Measured on iOS 27.3 for "Abg 09" at each whole point size, 9 through 22.
# Each row gives line height, first baseline, ink above and below that
# baseline, all in pixels. The second column uses the same fonts in a
# taller box. The final eleven labels exercise preferred and weighted fonts.
LINES = (
    (33, 26, 20, 5), (36, 29, 23, 6), (40, 31, 25, 7), (43, 34, 27, 7),
    (47, 37, 29, 8), (51, 40, 31, 8), (54, 43, 34, 9), (58, 46, 36, 9),
    (61, 49, 38, 10), (65, 51, 40, 10), (69, 54, 42, 11), (72, 57, 44, 12),
    (76, 60, 46, 12), (79, 63, 48, 13),
)
SIZES = (*range(9, 23), 11, 12, 13, 15, 16, 17, 17, 20, 22, 10, 17)


class LabelLayout(EngineCase):
    def check_columns(self, profile, width, height):
        args = dict(self.inspect("labels"), profile=profile, language="en-US", offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
        tree = run.call("tree")
        shot = run.call("shot", {"scale": 3})
        self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
        _, rows = decode(shot["data"], width * 3, height * 3, "srgb")
        image = list(rows)

        for column in (0, 1):
            top = 66 * 3
            start = (18 + 180 * column) * 3 * 4
            blank = b"\xff" * (156 * 3 * 4)
            for i, points in enumerate(SIZES):
                line, baseline, above, below = LINES[points - 9]
                box = 90 if column else line
                key = f"label.{column}.{i}"
                with self.subTest(profile=profile, label=key):
                    actual = [int(v) for v in node(tree, key)["label"].split(",")]
                    self.assertEqual(actual, [top, box, line, line, baseline])
                    # The anchor belongs to the unpadded line. UIKit centers
                    # the ink in the allocated bounds, rounding up at half a pixel.
                    origin = (box - line + 1) // 2 + baseline
                    ink = [dy for dy in range(box)
                           if image[top + dy][start:start + len(blank)] != blank]
                    self.assertTrue(ink)
                    self.assertEqual((min(ink), max(ink) + 1), (origin - above, origin + below))
                top += box + (0 if column else 12)

    def test_default_profile(self):
        self.check_columns("iphone-17-pro", 402, 874)

    def test_smaller_profile(self):
        self.check_columns("iphone-15-pro", 393, 852)


if __name__ == "__main__":
    unittest.main(verbosity=2)
