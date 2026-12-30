"""Measure the selected UIKit child and hit real tab controls after rotation."""
import json
import unittest

from lifecycle import EngineCase, center, node, until


PAGES = ("home", "saved", "settings")


class TabLayout(EngineCase):
    def check_profile(self, profile, width, height, inset):
        args = dict(self.inspect("tabs"), profile=profile, offline=True)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertIs(run.call("hello")["offline"], True)
        selected = 0
        selections = [0, 0, 0]
        taps = [0, 0, 0]

        def observe(landscape):
            self.assertTrue(run.call("settle", {"quiet_ms": 300})["stable"])
            tree = run.call("tree")
            geometry = tree["geometry"]
            app = json.loads(node(tree, "tabs.metrics")["value"])
            w, h = (height, width) if landscape else (width, height)
            top, side, bottom, bar = (0, inset, 20, 64) if landscape else (inset, 0, 34, 83)
            detail = (profile, w, h, selected, app)
            self.assertEqual([geometry["width"], geometry["height"]], [w, h])
            self.assertEqual(app["window"], [0, 0, w, h], detail)
            self.assertEqual(app["windowInsets"], [top, side, bottom, side], detail)
            self.assertEqual(app["selected"], selected, detail)
            self.assertEqual(app["selections"], selections, detail)
            self.assertEqual(app["taps"], taps, detail)
            self.assertIs(app["customInsets"], True, detail)
            self.assertEqual(node(tree, "screen." + PAGES[selected])["label"], PAGES[selected].title())
            action = node(tree, "action." + PAGES[selected])
            self.assertFalse(action.get("offscreen") or action.get("covered"), detail)

            # The window can resize before the child updates its bottom inset.
            # Check the settled child before any touch can trigger another layout.
            self.assertEqual(app["contentInsets"], [top, side, bar, side], detail)
            self.assertEqual(app["safeContent"], [side, top, w - 2 * side, h - top - bar], detail)
            self.assertEqual(app["bar"], [0, h - bar, w, bar], detail)
            self.assertEqual(app["fit"], [w, bar], detail)
            self.assertEqual(app["intrinsic"], [-1, bar], detail)
            self.assertEqual(app["bounds"], [0, 0, w, bar], detail)
            self.assertEqual(app["gamut"], 1, detail)  # UIDisplayGamutP3
            self.assertEqual(app["visibleBar"], app["bar"], detail)
            self.assertEqual(app["barInsets"], [0, side, bottom, side], detail)
            # On the phone, a point just inside the top edge hits the
            # platter in either orientation. The bottom margin passes through.
            for key in ("barHits", "visibleBarHits"):
                self.assertEqual(app[key], [True, False, False, True, False], detail)
            for kind in ("button", "icon", "title"):
                frames, hits = app[kind + "s"], app[kind + "Hits"]
                self.assertGreaterEqual(len(frames), len(PAGES), detail)
                self.assertEqual(len(hits), len(frames), detail)
                for (x, y, dx, dy), probes in zip(frames, hits):
                    self.assertTrue(0 <= x < x + dx <= w and 0 <= y < y + dy <= h, detail)
                    self.assertEqual(probes, [True] * 5, detail)

            # UIKit can expose multiple views for one button. Use the measured
            # positions, including the uneven button widths in landscape.
            buttons = sorted(set(map(tuple, app["buttons"])))
            self.assertEqual(len(buttons), len(PAGES), detail)
            # UIKit snaps each edge to a physical pixel. The same three
            # titles have equal portrait widths and unequal landscape widths.
            edges = [(round(3 * x), round(3 * (x + dx))) for x, _, dx, _ in buttons]
            if landscape:
                start = (w - 264) * 3 // 2
                offsets = [(0, 251), (263, 498), (510, 792)]
            else:
                start = ((w - 266) * 3 + 1) // 2
                offsets = [(0, 282), (258, 540), (516, 798)]
            self.assertEqual(edges, [(start + left, start + right) for left, right in offsets], detail)
            # The same symbol can acquire a different configuration inside
            # the button. Check the displayed image and both label weights
            # against the 3x iOS reference, including the return rotation.
            if landscape:
                icons = [(18, 24, 73, 62), (18, 23, 53, 63), (18, 24, 63, 62)]
                titles = [(115, 33, 100, 43), (115, 33, 104, 43), (95, 33, 104, 43),
                          (95, 33, 108, 43), (105, 33, 141, 43), (105, 33, 148, 43)]
            else:
                icons = [(91, 18, 100, 84), (105, 17, 73, 86), (98, 16, 86, 86)]
                titles = [(97, 105, 88, 36), (98, 105, 87, 36), (95, 105, 92, 36),
                          (96, 105, 91, 36), (78, 105, 127, 36), (79, 105, 124, 36)]

            def relative_frames(name, copies):
                frames = sorted(set(tuple(round(v * 3) for v in frame) for frame in app[name]))
                self.assertEqual(len(frames), len(buttons) * copies, detail)
                return [(ix - round(3 * x), iy - round(3 * y), iw, ih)
                        for (ix, iy, iw, ih), (x, y, _, _) in zip(frames, sorted(buttons * copies))]

            self.assertEqual(relative_frames("icons", 1), icons, detail)
            self.assertEqual(relative_frames("titles", 2), titles, detail)
            for x, y, dx, dy in buttons:
                # The lower margin is 21 points in portrait and 20 in
                # landscape, plus four points inside each end of the bar.
                self.assertEqual((h - (y + dy), dy), (24, 36) if landscape else (25, 54), detail)
                self.assertTrue(any(x <= ix + iw / 2 < x + dx and y <= iy + ih / 2 < y + dy
                                    for ix, iy, iw, ih in app["icons"]), detail)
            return geometry["revision"], buttons, action

        def rotate(landscape):
            target, opposite = ("landscape", "portrait") if landscape else ("portrait", "landscape")
            # Reserve first so the three requests run back to back without
            # reading an intermediate layout or waiting for the first resize.
            tickets = [self.client.reserve() for _ in range(3)]
            for orientation, ticket in zip((target, opposite, target), tickets):
                self.assertTrue(run.call("rotate", {"orientation": orientation}, ticket)["dispatched"])
            size = [height, width] if landscape else [width, height]
            until(lambda: run.call("look")["size"] == size)
            return observe(landscape)

        def touch_once(revision, x, y):
            ticket = self.client.reserve()
            request = dict(revision=revision, x=x, y=y)
            self.assertTrue(run.call("touch", request, ticket)["dispatched"])
            self.assertEqual(run.call("touch", request, ticket)["state"], "complete")

        observe(False)
        rotate(True)
        # Exercise both axes before the first selection. Then carry a selected
        # noninitial child across each rotation and revisit all three pages.
        for landscape, order in ((False, (1, 2)), (True, (0, 1, 2)), (False, (0,))):
            revision, buttons, action = rotate(landscape)
            for index in order:
                x, y, dx, dy = buttons[index]
                # The inner edges of adjacent controls can overlap. Sample the
                # two outer edges and the middle button's center instead.
                point = (x + 5, x + dx / 2, x + dx - 5)[index]
                touch_once(revision, point, y + dy / 2)
                selections[index] += 1
                selected = index
                revision, buttons, action = observe(landscape)
                touch_once(revision, *center(action))
                taps[index] += 1
                revision, buttons, action = observe(landscape)

    def test_default_profile(self):
        self.check_profile("iphone-17-pro", 402, 874, 62)

    def test_smaller_profile(self):
        self.check_profile("iphone-15-pro", 393, 852, 59)


if __name__ == "__main__":
    unittest.main(verbosity=2)
