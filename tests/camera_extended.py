"""Camera geometry and configuration changes through public controls.

The fixture exposes mount before start, then turn, mirror, region and stage.
Stage and Commit are consecutive taps on the same control. All screenshot
observations are made in memory at one pixel per logical point.
"""
import unittest

from camera import CameraBase
from counter import node, pixel
from lifecycle import until


class CameraExtended(CameraBase):
    def plate(self, run, angle=90):
        x, y, width, height = node(run.call("tree"), "preview")["frame"]
        # Aspect fill rotates the source before fitting it to the view.
        w, h = (720, 1280) if angle in (90, 270) else (1280, 720)
        return x + width / 2, y + height / 2, max(width / w, height / h)

    def reflection(self, run, *, front=False, angle=90, mirrored=False):
        # The offset reflection in the blue plate moves with the lens.
        # Compare its red channel with the opposite side of the same frame
        # to distinguish a live flip from a label change or blank preview.
        x, y, scale = self.plate(run, angle)
        side = 58 if front else -58
        dx, dy = {0: (-60, -side), 90: (side, -60),
                  180: (60, side), 270: (-side, 60)}[angle]
        if mirrored:
            dx = -dx

        def rendered():
            image = run.call("shot", {"scale": 1})["data"]
            row = int(y + dy * scale)
            lit = pixel(image, int(x + dx * scale), row)
            dark = pixel(image, int(x - dx * scale), row)
            return lit[0] > dark[0] + 35 and lit[2] > lit[0]

        until(rendered)

    def test_rotation_coordinator_tracks_scene_and_notifies_both_angles(self):
        run = self.start(view=True)

        def angles(expected):
            until(lambda: node(run.call("tree"), "turn").get("value") == expected)
            self.labels(run, turn="90°")  # The fixture leaves its preview connection alone.

        angles("90/90 0/0 1")
        self.change(run, "rotate", orientation="landscape")
        angles("0/0 1/1 3")
        self.change(run, "rotate", orientation="portrait")
        angles("90/90 2/2 1")

    def test_flip_changes_pixels_without_a_source_revision(self):
        run = self.start()
        self.reflection(run)
        for position in ("Front", "Back"):
            self.press(run, "flip")
            self.live(run, position, "blue")
            self.state(run, source=1, qr_enabled=False)
            self.reflection(run, front=position == "Front")

    def test_view_backed_preview_rotates_and_mirrors_independently_of_jpeg(self):
        run = self.start(view=True)
        self.labels(run, turn="90°", mirror="Mirror")
        self.reflection(run)
        landscape = "landscape" in run.call("hello")["orientations"]
        for angle in (180, 270, 0, 90):
            if landscape and angle in (180, 90):
                wide = angle == 180
                self.change(run, "rotate", orientation="landscape" if wide else "portrait")
                self.assertTrue(run.call("settle", {"quiet_ms": 250})["stable"])
                tree = run.call("tree")
                x, _, width, _ = node(tree, "preview")["frame"]
                # In landscape the tools move into a column beside the preview.
                self.assertEqual(node(tree, "turn")["frame"][0] >= x + width, wide)
            self.press(run, "turn")
            self.labels(run, turn=f"{angle}°")
            self.reflection(run, angle=angle)
            if angle == 180:
                self.press(run, "mirror")
                self.labels(run, mirror="Mirrored")
                self.reflection(run, angle=angle, mirrored=True)
                # The view-backed path uses default photo settings. Rotating
                # the preview must leave video and JPEG dimensions intact.
                self.photo(run, 1, "blue")
                self.live(run, "Back", "blue")
                self.press(run, "mirror")
                self.labels(run, mirror="Mirror")
        self.state(run, source=1, photos=1)

    def test_white_margin_does_not_consume_the_qr_revision(self):
        run = self.start(view=True)
        self.press(run, "region")
        self.labels(run, region="Margin")
        self.press(run, "scan")
        self.change(run, "camera_source", source=2, qr="margin")
        # Wait for eight fresh red frames with the detector armed.
        self.live(run, "Back", "red")
        self.state(run, source=2, scans=0, qr_enabled=True)
        self.labels(run, qr="Scanning")
        x, y, scale = self.plate(run)
        image = run.call("shot", {"scale": 1})["data"]
        white = pixel(image, int(x + (.207 - .5) * 720 * scale), int(y))
        self.assertGreater(min(white), 230)
        # The scan region stays in source coordinates. Verify the overlay
        # geometry after a preview rotation and reflection, then expand the
        # region without sending a second source command.
        self.press(run, "turn")
        self.press(run, "mirror")
        self.labels(run, turn="180°", mirror="Mirrored", qr="Scanning")
        self.state(run, scans=0)
        self.press(run, "region")
        self.labels(run, region="Full", qr="QR 1 · margin")
        self.state(run, scans=1)

    def test_lens_change_preserves_the_last_frame_until_commit(self):
        run = self.start()
        self.press(run, "scan")
        self.press(run, "stage")
        self.labels(run, session="Staged", stage="Commit", position="Back")
        self.state(run, running=True, position="back")
        frames = run.call("camera")["frames"]
        self.change(run, "camera_source", source=2, qr="commit")
        self.quiet(run)
        self.state(run, source=2, position="back", frames=frames, scans=0)
        self.labels(run, video="8 frames · 720x1280 · blue", qr="Scanning")
        self.reflection(run)
        self.press(run, "stage")
        self.live(run, "Front", "red")
        self.labels(run, stage="Stage", qr="QR 1 · commit")
        self.preview(run, "red")
        self.state(run, source=2, position="front", scans=1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
