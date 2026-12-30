"""Compare foreground roles, explicit colors and a stock stepper after appearance changes."""
import os
import unittest

from lifecycle import EngineCase, node, until
from visual_pairs import decode


# The same 3x iOS 27.3 build drew these strips on opaque white and black.
# Each entry is one sRGB sample taken from the interior of a swatch.
REFERENCE = {
    "light": {
        "foreground": "000000 8a8a8e c5c5c7 ddddde eeeeef",
        "system": "000000 8a8a8e c5c5c7 ddddde c5c5c7",
        "fills": "e4e4e6 e9e9eb efeff0 f4f4f5 c6c6c8",
        "mixed": "000000 8a8a8e bdbdbd f3f3f3 ffffff",
    },
    "dark": {
        "foreground": "ffffff 8d8d93 464649 252526 121213",
        "system": "ffffff 8d8d93 464649 252526 464649",
        "fills": "2b2b2e 262629 1c1c1f 151517 323235",
        "mixed": "ffffff 8d8d93 000000 000000 3f3f3f",
    },
}


class RoleSamples(EngineCase):
    def measure(self, profile, width, height):
        args = dict(self.inspect("color-roles"), profile=profile, offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        until(lambda: any(n.get("id") == "foreground" for n in run.call("tree")["nodes"]))
        for phase, style in enumerate(("light", "dark", "light")):
            if phase:
                self.assertTrue(run.call("appearance", {"value": style}, self.client.reserve())["dispatched"])
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            tree = run.call("tree")
            shot = run.call("shot", {"scale": 3})
            self.assertEqual(shot["geometry"]["revision"], tree["geometry"]["revision"])
            _, scanlines = decode(shot["data"], width * 3, height * 3, "srgb")
            pixels = list(scanlines)

            def rgb(x, y):
                start = round(3 * x) * 4
                return pixels[round(3 * y)][start:start + 3].hex()

            samples = {}
            for name in REFERENCE[style]:
                x, y, w, h = node(tree, name)["frame"]
                self.assertEqual((w, h), (300, 40))
                samples[name] = [rgb(x + (i + 0.5) * w / 5, y + h / 2) for i in range(5)]

            # Stay clear of the symbol, center rule and rounded ends.
            for side in ("Increment", "Decrement"):
                x, y, w, h = node(tree, "items-" + side)["frame"]
                self.assertEqual(rgb(x + w / 2, y + 5), REFERENCE[style]["foreground"].split()[-1])
            yield phase, style, samples


class ColorRoles(RoleSamples):
    def check_colors(self, profile, width, height):
        for phase, style, samples in self.measure(profile, width, height):
            for name, expected in REFERENCE[style].items():
                with self.subTest(profile=profile, phase=phase, style=style, strip=name):
                    if name == "fills":
                        # The final swatch is a separate shape style. Exercise it
                        # independently so its failure cannot hide a changed fill.
                        self.assertEqual(samples[name][:-1], expected.split()[:-1])
                    else:
                        self.assertEqual(samples[name], expected.split())

    def test_default_profile(self):
        self.check_colors("iphone-17-pro", 402, 874)

    def test_smaller_profile(self):
        self.check_colors("iphone-15-pro", 393, 852)


class SeparatorParity(RoleSamples):
    def setUp(self):
        super().setUp()
        self.observed = {}
        self.reference = {}
        for profile, w, h in (("iphone-17-pro", 402, 874), ("iphone-15-pro", 393, 852)):
            for phase, style, samples in self.measure(profile, w, h):
                actual = samples["fills"][-1]
                target = REFERENCE[style]["fills"].split()[-1]
                # Only the measured alias to the fourth foreground is known.
                # Launch, capture and any other color regression must fail.
                self.assertIn(actual, (target, REFERENCE[style]["foreground"].split()[3]))
                key = (profile, phase, style)
                self.observed[key] = actual
                self.reference[key] = target

    def test_swiftui_separator_matches_ios(self):
        self.assertEqual(self.observed, self.reference)

    if os.environ.get("APPSIM_STRICT_COLORS") != "1":
        test_swiftui_separator_matches_ios = unittest.expectedFailure(test_swiftui_separator_matches_ios)


if __name__ == "__main__":
    unittest.main(verbosity=2)
