"""Phone geometry and capture checks from both sides of the agent boundary."""
import os
from pathlib import Path
import struct
import subprocess
import time
from typing import NamedTuple
import unittest

from lifecycle import EngineCase, EngineError, ROOT, center, node, until
from counter import initial_tree, pixel
from line_rows import ink as row_ink
from visual_pairs import decode


class Profile(NamedTuple):
    width: int
    height: int
    top: int
    side: int


DEFAULT = Profile(402, 874, 62, 62)
SMALLER = Profile(393, 852, 59, 59)


def decode_reference_frame(png):
    """Decode the original pixel grid. Do not resize, crop or mask differences."""
    if (len(png) < 29 or png[:8] != b"\x89PNG\r\n\x1a\n" or png[12:16] != b"IHDR"
            or struct.unpack_from(">IIB", png, 16) != (1206, 2622, 8) or png[25] not in (2, 6)):
        raise ValueError("Expected a 1206 × 2622, 8-bit RGB or RGBA PNG")
    rgba = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "image2pipe", "-c:v", "png", "-noautorotate", "-i", "pipe:0",
         "-frames:v", "1", "-pix_fmt", "rgba", "-f", "rawvideo", "pipe:1"],
        input=png, stdout=subprocess.PIPE, check=True, timeout=10,
    ).stdout
    if len(rgba) != 1206 * 2622 * 4:
        raise ValueError("Unexpected decoded frame size")
    return rgba


def pixel_errors(expected, actual):
    if len(expected) != len(actual) or len(actual) % 4:
        raise ValueError("Frame sizes differ")
    mismatches = maximum = 0
    for index, (left, right) in enumerate(zip(memoryview(expected).cast("I"),
                                             memoryview(actual).cast("I"))):
        if left == right:
            continue
        mismatches += 1
        for channel in range(index * 4, index * 4 + 4):
            maximum = max(maximum, abs(expected[channel] - actual[channel]))
    return mismatches, maximum


class PhoneProfile(EngineCase):
    def check_geometry(self, geometry, landscape=False, larger_text=False, profile=DEFAULT):
        points = (profile.width, profile.height)
        if landscape:
            points = points[::-1]
        self.assertEqual((geometry["width"], geometry["height"]), points)
        self.assertEqual(geometry["scale"], 3)
        visual = geometry["visual"]
        self.assertEqual(visual["idiom"], "phone")
        self.assertEqual(visual["horizontal"], "compact")
        self.assertEqual(visual["vertical"], "compact" if landscape else "regular")
        self.assertIn(visual["titlebar"], ("absent", "hidden"))
        self.assertGreaterEqual(visual["statusBarHeight"], 0)
        if larger_text:
            self.assertGreater(visual["bodyPointSize"], 17)
        else:
            self.assertEqual(visual["bodyPointSize"], 17)
        area = visual["safeArea"]
        self.assertEqual(tuple(area[edge] for edge in ("top", "left", "bottom", "right")),
                         (0, profile.side, 20, profile.side) if landscape else (profile.top, 0, 34, 0))

    def check_capture(self, run, tree, scale, green=False):
        geometry = tree["geometry"]
        x, y = center(node(tree, "marker"))
        end = time.monotonic() + 5
        while True:
            shot = run.call("shot", {"scale": scale})
            self.assertEqual(shot["scale"], scale)
            self.assertEqual(shot["geometry"]["revision"], geometry["revision"])
            png = shot["data"]
            self.assertEqual(png[:8], b"\x89PNG\r\n\x1a\n")
            self.assertEqual(struct.unpack_from(">II", png, 16),
                             (geometry["width"] * scale, geometry["height"] * scale))
            rgb = pixel(png, int(x * scale), int(y * scale))
            if rgb == ((0, 255, 0) if green else (255, 0, 0)):
                return png
            if time.monotonic() >= end:
                self.fail(f"marker failed to converge at {scale}x: {rgb}")
            time.sleep(.05)

    def read_controls(self, run, landscape=False, larger_text=False, profile=DEFAULT):
        end = time.monotonic() + 5
        previous = None
        while True:
            tree = run.call("tree")
            fields = {entry.get("id"): entry for entry in tree["nodes"]}
            label = fields.get("display", {}).get("label", "")
            if "device=" in label and {"marker", "body", "toggle", "fixed"} <= fields.keys():
                values = {k: float(v) for k, v in (pair.split("=") for pair in label.split())}
                geometry = tree["geometry"]
                # The new font can arrive one layout pass before its frame.
                # Require a stable tree inside the same observation budget.
                if (previous == tree["revision"]
                        and values["width"] == geometry["width"] == (profile.height if landscape else profile.width)
                        and values["bar"] > 0 and (values["body"] > 17) == larger_text
                        and values["body"] == geometry["visual"]["bodyPointSize"]
                        and values["footnote"] == values["preferredNote"]
                        and values["left"] == (profile.side if landscape else 0)):
                    break
            previous = tree["revision"]
            if time.monotonic() >= end:
                frame = fields.get("body", {}).get("frame")
                visual = tree["geometry"]["visual"]
                self.fail(f"missing or stale app display metrics: {label} bodyFrame={frame} window={visual}")
            time.sleep(.05)

        self.check_geometry(geometry, landscape, larger_text, profile)
        self.assertEqual((values["device"], values["trait"]), (0, 0))
        self.assertEqual((values["width"], values["height"]), (geometry["width"], geometry["height"]))
        self.assertEqual((values["pixelsX"], values["pixelsY"]), (profile.width * 3, profile.height * 3))
        self.assertEqual((values["scale"], values["native"], values["display"]), (3, 3, 3))
        self.assertEqual((values["automatic"], values["semantic"], values["sameface"]), (1, 1, 1))
        self.assertEqual(values["body"], values["preferred"])
        self.assertEqual(values["fixed"], 17)
        self.assertEqual(values["sliding"], 1)
        self.assertLessEqual(values["bar"], 100)
        area = geometry["visual"]["safeArea"]
        self.assertEqual({key: values[key] for key in area}, area)
        self.assertEqual(fields["marker"]["frame"][0], area["left"] + 20)
        self.assertEqual(fields["marker"]["frame"][2:], [44, 44])
        for key in ("body", "toggle", "marker"):
            x, y, width, height = fields[key]["frame"]
            self.assertGreaterEqual(x, area["left"])
            self.assertGreaterEqual(y, area["top"])
            self.assertLessEqual(x + width, geometry["width"] - area["right"])
            self.assertLessEqual(y + height, geometry["height"] - area["bottom"])
        # A desktop checkbox is square. The default phone switch has a track.
        w, h = fields["toggle"]["frame"][2:]
        self.assertGreater(w, h)
        print(f"Phone profile {label} bodyFrame={fields['body']['frame']} switch={w}x{h}", flush=True)
        return tree

    def test_phone_scene_controls_and_rotation(self):
        run = self.launch("visual-profile").ready()
        tree = self.read_controls(run)
        self.check_capture(run, tree, 1)
        self.check_capture(run, tree, 2)
        self.check_capture(run, tree, 3)
        self.assertTrue(run.tap("toggle")["dispatched"])
        self.check_capture(run, run.call("tree"), 3, green=True)
        for orientation in ("landscape", "portrait"):
            old = tree["geometry"]["revision"]
            run.call("rotate", {"orientation": orientation}, self.client.reserve())
            until(lambda: run.call("geometry")["geometry"]["revision"] != old)
            tree = self.read_controls(run, landscape=orientation == "landscape")
            self.check_capture(run, tree, 3, green=True)

    def test_invalid_scale_is_rejected_before_capture(self):
        run = self.launch("swift-uikit").ready()
        for scale in (0, 4, -1, 1.5, True, "3", None):
            with self.subTest(scale=scale), self.assertRaisesRegex(EngineError, "invalid_request"):
                run.call("shot", {"scale": scale})
        self.assertEqual(run.call("shot")["scale"], 1)

    def test_smaller_profile_uses_its_own_metrics(self):
        args = self.inspect("visual-profile")
        args["profile"] = "iphone-15-pro"
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        tree = self.read_controls(run, profile=SMALLER)
        self.check_capture(run, tree, 3)
        run.call("rotate", {"orientation": "landscape"}, self.client.reserve())
        tree = self.read_controls(run, landscape=True, profile=SMALLER)
        self.check_capture(run, tree, 3)

    def check_row_ink(self, run, elements, profile):
        # Half-open vertical ink ranges relative to each row at 3x on
        # iOS 27.3. A one-pixel baseline change won't move the AX frame.
        expected = {
            "plain": ((60, 99), None),
            "calendar": ((62, 99), (50, 109)),
            "mic": ((60, 108), (46, 114)),
            "bookmark": ((60, 99), (45, 113)),
        }
        shot = run.call("shot", {"scale": 3})
        _, scanlines = decode(shot["data"], profile.width * 3, profile.height * 3, "srgb")
        pixels = list(scanlines)
        for name, (title, image) in expected.items():
            x, y, width, height = elements[name]["frame"]
            lines = pixels[y * 3:(y + height) * 3]

            def ink(left, right):
                # Both black text and tinted symbols have low red values
                # on the white cell. Stay clear of the top and bottom edges.
                lo, hi = (x + left) * 12, (x + right) * 12
                rows = [i for i in range(1, len(lines) - 1) if min(lines[i][lo:hi:4]) < 160]
                self.assertTrue(rows, name)
                return min(rows), max(rows) + 1

            self.assertEqual(ink(54 if image else 10, width - 10), title, name)
            if image:
                self.assertEqual(ink(10, 54), image, name)

    def check_symbol_rows(self, profile, model):
        args = dict(self.inspect("symbol-rows"), profile=profile, offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()

        def rows():
            return {item.get("id"): item for item in run.call("tree")["nodes"]}

        until(lambda: "model" in rows())
        run.call("settle", {"quiet_ms": 300})
        initial = rows()
        self.assertEqual(initial["model"]["label"], model)
        # Measured with the same one-line labels on the phone reference.
        # A large symbol must not displace the rows that follow it.
        for index, name in enumerate(("plain", "calendar", "mic", "bookmark")):
            _, y, _, height = initial[name]["frame"]
            self.assertEqual(height, 52, name)
            self.assertEqual(y, initial["plain"]["frame"][1] + index * height, name)
        self.assertGreater(initial["wrapped"]["frame"][3], 70)
        self.assertEqual(initial["tall"]["frame"][3], 110)
        phone = SMALLER if profile == "iphone-15-pro" else DEFAULT
        self.check_row_ink(run, initial, phone)
        self.assertTrue(run.tap("bookmark")["dispatched"])
        until(lambda: rows().get("bookmark", {}).get("label") == "Bookmarks 1")
        self.assertTrue(run.call("text_size", {"value": "XXL"}, self.client.reserve())["dispatched"])
        until(lambda: rows().get("mic", {}).get("frame", [0] * 4)[3] > 52)
        self.assertTrue(run.call("text_size", {"value": "L"}, self.client.reserve())["dispatched"])
        until(lambda: rows().get("bookmark", {}).get("frame") == initial["bookmark"]["frame"])
        self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
        self.check_row_ink(run, rows(), phone)

    def check_control_ink(self, run, tree, frames):
        # Vertical spans at 3x on the reference form, measured from each
        # rounded accessibility origin. Keep both lines of the wrapped
        # title separate and sample left of the UIKit controls.
        expected = {
            "sync": [(61, 108)],
            "copies-Decrement": [(30, 77)],
            "events": [(62, 99)],
            "wrapped": [(57, 96), (123, 162)],
            "padded": [(74, 119)],
            "fixed": [(83, 131)],
            "minimum": [(74, 122)],
            "standalone": [(10, 58)],
            "exact": [(67, 106)],
        }
        geometry = tree["geometry"]
        shot = run.call("shot", {"scale": 3})
        self.assertEqual(shot["geometry"]["revision"], geometry["revision"])
        _, scanlines = decode(shot["data"], geometry["width"] * 3, geometry["height"] * 3, "srgb")
        pixels = list(scanlines)
        x = frames["sync"][0]
        for key, spans in expected.items():
            _, y, _, height = node(tree, key)["frame"]
            left = 54 if key == "events" else 10
            lines = pixels[y * 3:(y + height) * 3]
            self.assertEqual(row_ink(lines, (x + left) * 3, (204 - left) * 3), spans, key)

    def check_form_rows(self, profile):
        args = dict(self.inspect("form-rows"), profile=profile, offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        until(lambda: any(n.get("id") == "exact" for n in run.call("tree")["nodes"]))

        def settled():
            self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
            tree = run.call("tree")
            self.assertFalse(tree["partial"])
            return tree

        tree = settled()
        fields = ("sync", "events", "wrapped", "padded", "fixed", "minimum", "exact")
        frames = {key: node(tree, key)["frame"] for key in fields}
        # The reference measures 60 1/3 points for the inset row and
        # 72 1/3 for two lines. The tree reports integer point values.
        self.assertEqual([frames[key][3] for key in fields], [52, 52, 72, 60, 68, 62, 58])
        y = frames["sync"][1]
        self.assertEqual(frames["events"][1], y + 104)
        self.assertEqual(frames["wrapped"][1], y + 156)
        self.assertEqual(frames["exact"][1] - frames["minimum"][1], 62 + 58)
        self.assertEqual(node(tree, "separate")["frame"][2:], [61, 28])
        self.assertEqual(node(tree, "standalone")["role"], "text")

        self.check_control_ink(run, tree, frames)

        # Exercise the lower and upper edges of the original controls.
        # Only the enclosing rows should change size.
        for name, edge, count in (("copies-Increment", 1, "3"), ("copies-Decrement", -1, "2")):
            control = node(tree, name)
            self.assertEqual(control["frame"][1:], [y + 62, 47, 32])
            x, middle = center(control)
            point = dict(x=x, y=middle + edge * 12, revision=tree["geometry"]["revision"])
            self.assertTrue(run.call("touch", point, self.client.reserve())["dispatched"])
            tree = settled()
            self.assertEqual(node(tree, name)["value"], count)
            self.assertEqual({key: node(tree, key)["frame"] for key in fields}, frames)

        x, y, width, height = frames["sync"]
        point = dict(x=x + width - 52, y=y + height / 2 + 10, revision=tree["geometry"]["revision"])
        self.assertTrue(run.call("touch", point, self.client.reserve())["dispatched"])
        tree = settled()
        self.assertEqual(node(tree, "events")["value"], "0")
        self.assertEqual(node(tree, "separate")["value"], "0")
        self.assertTrue(run.tap("separate")["dispatched"])
        tree = settled()
        self.assertEqual(node(tree, "separate")["value"], "1")
        self.assertEqual(node(tree, "events")["value"], "0")
        self.assertEqual({key: node(tree, key)["frame"] for key in fields}, frames)

    def test_form_rows(self):
        self.check_form_rows("iphone-17-pro")

    def test_smaller_form_rows(self):
        self.check_form_rows("iphone-15-pro")

    def test_initial_slider_tracks_follow_the_bindings(self):
        args = dict(self.inspect("initial-controls"), profile="iphone-17-pro",
                    offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        until(lambda: any(item.get("id") == "reset" for item in run.call("tree")["nodes"]))

        def check_tracks(expected):
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            tree = run.call("tree")
            rgba = decode_reference_frame(run.call("shot", {"scale": 3})["data"])
            stride = 3 * tree["geometry"]["width"]
            for key, value, filled in expected:
                with self.subTest(control=key, value=value):
                    item = node(tree, key)
                    self.assertEqual(item["value"], value)
                    x, y, width, height = item["frame"]
                    # Count blue pixels through the center of the actual track.
                    # The thumb occupies part of the width at either extreme.
                    line = int((y + height / 2) * 3)
                    start = 4 * (line * stride + x * 3)
                    end = start + width * 3 * 4
                    blue = sum(rgba[i + 2] - rgba[i] > 125 for i in range(start, end, 4))
                    self.assertAlmostEqual(blue, filled, delta=3)

        # Original 3x phone measurements. Accessibility alone passed even
        # when the host rendered all three controls at their minimum.
        check_tracks([("low", "35%", 309), ("high", "70", 660), ("empty", "0%", 0)])
        self.assertTrue(run.tap("reset")["dispatched"])
        check_tracks([("low", "80%", 702), ("high", "30", 219), ("empty", "0%", 0)])

    def test_default_and_custom_switch_tints(self):
        args = dict(self.inspect("initial-controls"), profile="iphone-17-pro",
                    offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        until(lambda: any(item.get("id") == "custom" for item in run.call("tree")["nodes"]))

        def check_switches(green, enabled):
            point = None
            self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
            tree = run.call("tree")
            rgba = decode_reference_frame(run.call("shot", {"scale": 3})["data"])
            stride = tree["geometry"]["width"] * 3
            for key, color, on in (("sync", green, enabled), ("custom", (255, 0, 0), True)):
                item = node(tree, key)
                self.assertEqual(item["value"], "1" if on else "0")
                x, y, width, height = item["frame"]
                # Count the solid tint on the centerline, avoiding a dependency
                # on the switch's trailing inset or the surrounding row height.
                line = int(3 * (y + height / 2))
                start = 4 * (line * stride + 3 * x)
                end = start + 4 * 3 * width
                rgb = bytes(color)
                hits = [i for i in range(start, end, 4) if rgba[i:i + 3] == rgb]
                if on:
                    self.assertGreater(len(hits), 30, key)
                    if key == "sync":
                        # The accessible row also includes the label. Touch
                        # the painted control, not the midpoint of the row.
                        column = (hits[len(hits) // 2] // 4) % stride
                        point = dict(x=column / 3, y=line / 3, revision=tree["geometry"]["revision"])
                else:
                    self.assertEqual(hits, [], key)
            return point

        check_switches((52, 199, 89), True)
        run.call("appearance", {"value": "dark"}, self.client.reserve())
        point = check_switches((48, 209, 88), True)
        self.assertIsNotNone(point)
        self.assertTrue(run.call("touch", point, self.client.reserve())["dispatched"])
        check_switches((48, 209, 88), False)

    def test_symbol_bitmaps_and_alignment(self):
        # Same fixture and operation on the 3x phone reference. SwiftUI
        # publishes the backing image dimensions. UIKit publishes scale,
        # width, height, top, bottom and baseline in physical pixels.
        for profile in ("iphone-17-pro", "iphone-15-pro"):
            with self.subTest(profile=profile):
                args = dict(self.inspect("symbol-rows"), profile=profile, offline=True)
                run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
                until(lambda: any(n.get("id") == "inspect" for n in run.call("tree")["nodes"]))
                self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
                self.assertTrue(run.tap("inspect")["dispatched"])
                until(lambda: node(run.call("tree"), "inspect").get("value"))
                values = node(run.call("tree"), "inspect")["value"].split("|")
                self.assertEqual(values[0].split(","), ["43x68", "45x69", "64x59", "66x63", "76x59"])
                self.assertEqual(values[1:4], ["3x52,62,2,-1,11", "3x48,42,-2,-2,7", "3x92,72,-3,-4,12"])
                self.assertEqual(values[4:6], ["1x18,20,1,-1,3", "2x34,42,2,0,8"])
                self.assertEqual(values[6], values[1])
                self.assertEqual(values[7], "26x14,1,2")  # App-drawn bitmap with explicit insets.

    def test_system_and_custom_list_separators(self):
        run = self.launch("symbol-rows").ready()
        until(lambda: any(item.get("id") == "mic" for item in run.call("tree")["nodes"]))
        # Sample the interior of each rule using the next row's top edge.
        # The same fixture was measured on a 3x phone in both appearances.
        for style, separator, surface in (("light", (232, 232, 232), (255, 255, 255)),
                                         ("dark", (56, 56, 59), (28, 28, 30))):
            with self.subTest(style=style):
                run.call("appearance", {"value": style}, self.client.reserve())
                run.call("settle", {"quiet_ms": 350})
                tree = run.call("tree")
                rgba = decode_reference_frame(run.call("shot", {"scale": 3})["data"])
                for row, expected in (("calendar", separator), ("mic", (255, 0, 0))):
                    x, y, width, _ = node(tree, row)["frame"]
                    column = int((x + width / 2) * 3)
                    stride = tree["geometry"]["width"] * 3
                    offset = ((y * 3 - 1) * stride + column) * 4
                    self.assertEqual(tuple(rgba[offset:offset + 3]), expected, row)
                    inside = offset + 4 * stride * 3
                    self.assertEqual(tuple(rgba[inside:inside + 3]), surface, row)

    def test_symbol_row_layout(self):
        self.check_symbol_rows("iphone-17-pro", "iPhone18,1")

    def test_smaller_symbol_row_layout(self):
        self.check_symbol_rows("iphone-15-pro", "iPhone16,1")

    def test_dynamic_type_changes_the_rendered_label(self):
        run = self.launch("visual-profile").ready()
        normal = node(self.read_controls(run), "body")["frame"]
        for size in ("XL", "XXL", "XL"):
            run.call("text_size", {"value": size}, self.client.reserve())
            larger = node(self.read_controls(run, larger_text=True), "body")["frame"]
            self.assertGreater(larger[3], normal[3])
            run.call("text_size", {"value": "L"}, self.client.reserve())
            self.assertEqual(node(self.read_controls(run), "body")["frame"], normal)

    def test_dynamic_type_keeps_the_last_of_consecutive_changes(self):
        run = self.launch("visual-profile").ready()
        normal = node(self.read_controls(run), "body")["frame"]
        # Issue commands without an observation or another client round trip
        # between them. UIKit may coalesce several changes into one layout.
        for sizes in (("XL", "L", "XXL"), ("L", "XL", "L"), ("XXL", "XL", "L")):
            tickets = [self.client.reserve() for _ in sizes]
            for size, ticket in zip(sizes, tickets):
                self.assertTrue(run.call("text_size", {"value": size}, ticket)["dispatched"])
            larger = sizes[-1] == "XXL"
            current = self.read_controls(run, larger_text=larger)
            self.assertEqual(current["geometry"]["visual"]["bodyPointSize"], 21 if larger else 17)
            frame = node(current, "body")["frame"]
            if larger:
                self.assertGreater(frame[3], normal[3])
            else:
                self.assertEqual(frame, normal)

    @unittest.skipUnless(os.environ.get("APPSIM_VISUAL_REFERENCE"),
                         "no matched portrait iOS reference PNG supplied")
    def test_paired_portrait_reference(self):
        reference = Path(os.environ["APPSIM_VISUAL_REFERENCE"])
        self.assertLessEqual(reference.stat().st_size, 16 * 1024 * 1024)
        expected = decode_reference_frame(reference.read_bytes())
        run = self.launch("visual-profile").ready()
        self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
        tree = self.read_controls(run)
        actual = decode_reference_frame(self.check_capture(run, tree, 3))
        area = tree["geometry"]["visual"]["safeArea"]
        first = int(area["top"] * 3) * 1206 * 4
        last = len(actual) - int(area["bottom"] * 3) * 1206 * 4
        for region, start, end in (("top", 0, first), ("content", first, last),
                                   ("bottom", last, len(actual))):
            with self.subTest(region=region):
                count, delta = pixel_errors(expected[start:end], actual[start:end])
                self.assertEqual(count, 0, f"{region}: {count} differing pixels, max RGBA delta {delta}")

    @unittest.skipUnless((ROOT / "build/fixtures/react-native/Counter.app").is_dir(),
                         "optional React Native app has not been built")
    def test_react_native_tracks_points_and_pixels(self):
        run = self.launch("react-native").ready()
        tree = initial_tree(run.call)
        self.check_geometry(tree["geometry"])
        self.assertEqual(node(tree, "marker")["frame"][2:], [64, 64])
        self.check_capture(run, tree, 3)
        self.assertTrue(run.tap("increment")["dispatched"])
        until(lambda: node(run.call("tree"), "count")["label"] == "1")
        self.check_capture(run, run.call("tree"), 3, green=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
