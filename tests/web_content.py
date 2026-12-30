"""Local main-document projection, partial reads and WebView redaction."""
import json
import time
import unittest

from lifecycle import EngineCase, center, node, until
from counter import pixel
from network import pair


class WebContent(EngineCase):
    def snapshot(self, run, since=None):
        tree = run.call("tree", {"since": since} if since else None)
        self.assertTrue(tree["partial"])
        self.assertNotIn("unchanged", tree)
        encoded = json.dumps(tree)
        for forbidden in ("-canary", "data:text", "about:blank", "?token="):
            self.assertNotIn(forbidden, encoded)
        for item in tree["nodes"]:
            if item.get("web"):
                self.assertNotIn("value", item)
                self.assertEqual(item["webView"], 0)
        return tree

    def open_page(self):
        run = self.launch("web").ready()

        def loaded():
            tree = self.snapshot(run)
            return (any(item.get("id") == "web-status" and item.get("label") == "Ready"
                        for item in tree["nodes"])
                    and tree["web"]["observed"] == 1)

        until(loaded, timeout=12)
        before = self.snapshot(run)
        self.assertEqual(before["web"], {"views": 2, "observed": 1})
        return run, before

    def wait_for_color(self, run, tree, x, y, color):
        def painted():
            image = run.call("shot")
            self.assertEqual(image["geometry"]["revision"], tree["geometry"]["revision"])
            red, green, blue = pixel(image["data"], int(x), int(y))
            if color == "green":
                return green > max(red, blue) + 40
            return blue > max(red, green) + 40

        until(painted)

    def tap_blue_control(self, run, tree, identifier):
        # WebKit can answer a DOM read before UIKit presents the frame.
        # Sample away from the text, then send exactly one native tap.
        button = node(tree, identifier)
        x, y = center(button)
        self.wait_for_color(run, tree, button["frame"][0] + 12, y, "blue")
        self.assertEqual(node(self.snapshot(run), identifier), button)
        receipt = run.call("touch", {"x": x, "y": y, "revision": tree["geometry"]["revision"]},
                           self.client.reserve())
        self.assertTrue(receipt["dispatched"])

    def check_offline_document(self, port=None):
        args = dict(self.inspect("web"), offline=True)
        if port is not None:
            args["loopback_port"] = port
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        self.assertEqual(hello["loopback_port"], port)

        def settled():
            tree = self.snapshot(run)
            status = node(tree, "web-status")["label"]
            return status == "Terminated" or (status == "Ready" and tree["web"]["observed"] == 1)

        until(settled, timeout=12)
        tree = self.snapshot(run)
        if node(tree, "web-status")["label"] == "Terminated":
            self.assertEqual(tree["web"], {"views": 2, "observed": 0})
            self.assertFalse(any(item.get("web") for item in tree["nodes"]))
            self.assertIsNone(port, "A loopback-enabled WebView must remain interactive")
            self.skipTest("Offline WebKit ended the main content process before interaction")
        self.assertEqual(tree["web"], {"views": 2, "observed": 1})
        button = node(tree, "web-go")
        self.tap_blue_control(run, tree, "web-go")
        until(lambda: node(self.snapshot(run), "web-go")["label"] == "Completed")
        self.wait_for_color(run, tree, button["frame"][0] + 12, center(button)[1], "green")

    def test_offline_static_document(self):
        self.check_offline_document()

    def test_offline_static_document_with_reserved_loopback_port(self):
        # Keep both address families reserved. The document has no requests.
        listeners = pair()
        for listener in listeners.values():
            self.addCleanup(listener.server_close)
        self.check_offline_document(listeners[4].server_address[1])

    def test_local_web_content(self):
        run, before = self.open_page()
        self.assertEqual(node(before, "web-title")["role"], "header")
        self.assertEqual(node(before, "web-link")["label"], "Link")
        web = [item for item in before["nodes"] if item.get("web")]
        self.assertTrue(any(item.get("secure") and not item.get("label") for item in web))
        self.assertEqual(node(before, "web-name")["role"], "textField")
        button = node(before, "web-go")
        self.assertEqual(button["label"], "Continue")
        self.assertEqual(button["role"], "button")
        for value, expected in zip(button["frame"], (44, 198, 150, 52), strict=True):
            self.assertAlmostEqual(value, expected, delta=1)

        # Neither a cached revision nor settling can turn a partial DOM
        # observation into a claim that the whole screen is unchanged.
        repeated = self.snapshot(run, before["revision"])
        self.assertEqual(node(repeated, "web-go")["frame"], button["frame"])
        self.assertEqual(run.call("settle", {"quiet_ms": 100})["reason"], "partial")

        self.tap_blue_control(run, before, "web-go")
        until(lambda: node(self.snapshot(run), "web-go")["label"] == "Completed")
        self.wait_for_color(run, before, button["frame"][0] + 12, center(button)[1], "green")
        run.disconnect()
        after = self.snapshot(run, before["revision"])
        self.assertNotEqual(after["revision"], before["revision"])
        self.assertEqual(node(after, "web-go")["label"], "Completed")
        start = time.monotonic()
        self.assertTrue(run.manage("stop")["accepted"])
        self.assertLess(time.monotonic() - start, 2)

    def test_visible_composite_field_and_output_stay_redacted(self):
        run, before = self.open_page()
        self.tap_blue_control(run, before, "web-fields")
        # Sample the empty right edge of each field. Neither the old controls
        # nor a missing document can satisfy both color checks.
        self.wait_for_color(run, before, 328, 269, "blue")
        self.wait_for_color(run, before, 328, 314, "green")
        form = self.snapshot(run, before["revision"])
        self.assertEqual(form["web"], before["web"])
        self.assertNotEqual(form["revision"], before["revision"])
        self.assertEqual(node(form, "web-form-title")["label"], "Form summary")
        self.assertEqual(node(form, "web-back")["label"], "Back")
        run.disconnect()
        repeated = self.snapshot(run)
        self.assertEqual(repeated["nodes"], form["nodes"])

    def test_local_fragment_scroll_reprojects_target_after_reconnect(self):
        run, before = self.open_page()
        self.assertNotIn("web-next", {item.get("id") for item in before["nodes"]})
        self.tap_blue_control(run, before, "web-link")
        # Verify :target and the scroll without relying on DOM inspection.
        # The WKWebView starts at (24, 150), the button at CSS (112, 820)
        # and the fragment address points to CSS y=700.
        self.wait_for_color(run, before, 148, 297, "blue")
        jumped = self.snapshot(run, before["revision"])
        self.assertEqual(jumped["web"], before["web"])
        self.assertNotEqual(jumped["revision"], before["revision"])
        self.assertNotIn("web-go", {item.get("id") for item in jumped["nodes"]})
        self.assertEqual(node(jumped, "web-destination")["label"], "Local destination")
        target = node(jumped, "web-next")
        self.assertEqual(target["label"], "Open detail")
        for value, expected in zip(target["frame"], (136, 270, 194, 54), strict=True):
            self.assertAlmostEqual(value, expected, delta=1)

        run.disconnect()
        resumed = self.snapshot(run, jumped["revision"])
        self.assertEqual(resumed["nodes"], self.snapshot(run)["nodes"])
        self.assertEqual(node(resumed, "web-next"), target)
        self.tap_blue_control(run, resumed, "web-next")
        self.wait_for_color(run, resumed, 148, 297, "green")
        after = self.snapshot(run, resumed["revision"])
        self.assertNotEqual(after["revision"], resumed["revision"])
        self.assertEqual(node(after, "web-next")["label"], "Opened")


if __name__ == "__main__":
    unittest.main(verbosity=2)
