"""Exercise a synthetic redirect through a WKWebView using native taps."""
from contextlib import ExitStack
import unittest

from lifecycle import EngineCase, until
from counter import pixel
from pix_checkout import configured, gateway, OUTCOMES


class Checkout(EngineCase):
    def open_page(self, *, offline=False, profile="iphone-17-pro"):
        contexts = ExitStack()
        self.addCleanup(contexts.close)
        self.server = contexts.enter_context(gateway())
        port = self.server.server_port
        path = str(contexts.enter_context(configured(port, self.server.reference)))
        build = self.client.manage("inspect", args={"path": path})["build"]
        args = dict(path=path, build=build, name="checkout", language="pt-BR",
                    profile=profile, offline=offline)
        if offline:
            args["loopback_port"] = port
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], offline)
        self.assertEqual(hello["loopback_port"], args.get("loopback_port"))
        self.assertEqual(self.server.state, "NEW")
        self.assertTrue(run.tap("checkout-open")["dispatched"])
        return run

    def exercise(self, action, label, *, replace_reference=False, **args):
        run = self.open_page(**args)

        def visible(text):
            return any(n.get("id") == "checkout-state" and n.get("label") == text
                       for n in run.call("tree")["nodes"])

        until(lambda: "PENDING" in self.server.events or visible("WebKit encerrado"), timeout=12)
        self.assertFalse(visible("WebKit encerrado"), "WebKit stopped before the form POST")
        self.assertEqual(self.server.events, ["order", "checkout", "PENDING"])
        tree = run.call("tree")
        self.assertEqual(tree["web"], {"views": 1, "observed": 0})
        self.assertTrue(tree["partial"])
        # The HTTP page intentionally stays out of the local DOM projection.
        # Use its known CSS layout and verify the real button has painted.
        geometry = tree["geometry"]
        first = int(geometry["visual"]["safeArea"]["top"]) + 78 + 120 + 26
        x = geometry["width"] // 2

        def painted():
            shot = run.call("shot")
            self.assertEqual(shot["geometry"]["revision"], geometry["revision"])
            red, green, blue = pixel(shot["data"], 62, first)
            return red < 20 and 85 < green < 120 and 75 < blue < 110

        until(painted)
        if replace_reference:
            # Keep the decision but make the redirect refer to a different order.
            with self.server.lock:
                self.server.reference = "pix-unrelated"
        y = first + 64 * ["approve", "cancel", "expire"].index(action)
        touch = dict(x=x, y=y, revision=geometry["revision"])
        self.assertTrue(run.call("touch", touch, self.client.reserve())["dispatched"])
        until(lambda: visible(label))
        self.assertNotIn("web", run.call("tree"))
        self.assertEqual(self.server.state, OUTCOMES[action])
        self.assertEqual(self.server.events, ["order", "checkout", "PENDING", action, OUTCOMES[action]])

    def test_authorization(self):
        self.exercise("approve", "Pix autorizado")

    def test_cancel(self):
        self.exercise("cancel", "Pix cancelado", profile="iphone-15-pro")

    def test_expiry(self):
        self.exercise("expire", "Pix expirado")

    def test_unrelated_authorization_cannot_confirm_this_order(self):
        self.exercise("approve", "Retorno inválido", replace_reference=True)

    def test_offline_with_loopback(self):
        self.exercise("approve", "Pix autorizado", offline=True)

    def test_offline_cancellation(self):
        self.exercise("cancel", "Pix cancelado", offline=True, profile="iphone-15-pro")

    def test_offline_expiration(self):
        self.exercise("expire", "Pix expirado", offline=True)

    def test_offline_form_cannot_use_another_port(self):
        contexts = ExitStack()
        self.addCleanup(contexts.close)
        allowed = contexts.enter_context(gateway())
        other = contexts.enter_context(gateway())
        path = str(contexts.enter_context(configured(other.server_port, other.reference)))
        build = self.client.manage("inspect", args={"path": path})["build"]
        args = dict(path=path, build=build, name="denied", offline=True,
                    loopback_port=allowed.server_port)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertTrue(run.tap("checkout-open")["dispatched"])
        until(lambda: any(n.get("id") == "checkout-state" and n.get("label") == "Falha de navegação"
                          for n in run.call("tree")["nodes"]))
        self.assertEqual(other.events, [])
        self.assertEqual(allowed.events, [])
        self.assertEqual(other.state, "NEW")


if __name__ == "__main__":
    unittest.main(verbosity=2)
