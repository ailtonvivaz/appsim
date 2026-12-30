"""A single fictitious order on a private loopback listener."""
import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs

ROOT = Path(__file__).resolve().parents[1]


@contextmanager
def configured(port, reference, path="/order", form=None):
    """Keep the original build immutable. Only this copy has listener details."""
    if not isinstance(port, int) or not 0 < port < 65536:
        raise ValueError("Invalid checkout port")
    if not re.fullmatch("[a-zA-Z0-9_-]{1,64}", reference):
        raise ValueError("Invalid order reference")
    if not re.fullmatch("/[a-zA-Z0-9._/-]{1,180}", path) or ".." in path or "//" in path:
        raise ValueError("Invalid order path")
    with tempfile.TemporaryDirectory(dir=ROOT / "build", prefix="checkout-") as tmp:
        app = Path(tmp) / "Checkout.app"
        shutil.copytree(ROOT / "build/fixtures/checkout/Checkout.app", app)
        config = app / "Info.plist"
        info = plistlib.loads(config.read_bytes())
        info.update(CheckoutPort=port, CheckoutReference=reference, CheckoutPath=path)
        if form is not None:
            info["CheckoutForm"] = form
        config.write_bytes(plistlib.dumps(info))
        yield app


# All markup is local. A real form submission leads to an HTTP 302 and a
# real button press posts a decision. Only polling can initiate the return.
PAGE = b"""<!doctype html>
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta charset="utf-8">
<title>Pix</title>
<style>
body {margin:0; padding:24px; color:#102536; font:16px -apple-system}
p {height:24px; line-height:24px; margin:0}
h1 {height:48px; line-height:48px; margin:0 0 24px}
button {display:block; width:100%; height:52px; border:0; border-radius:26px;
 margin:0 0 12px; font:600 16px -apple-system; color:#102536; background:#eef3f3}
button:first-of-type {background:#00665c; color:white}
</style>
<p>Pix &middot; Simula&ccedil;&atilde;o</p><h1>R$ 89,90</h1>
<button data-action="approve" disabled>Simular pagamento</button>
<button data-action="cancel" disabled>Cancelar</button>
<button data-action="expire" disabled>Deixar vencer</button>
<script>
const buttons = Array.from(document.querySelectorAll('button'));
async function poll() {
  const info = await (await fetch('/status')).json();
  if (info.redirectUrl) { location.href = info.redirectUrl; return; }
  for (const button of buttons) button.disabled = false;
  setTimeout(poll, 300);
}
for (const button of buttons) {
  button.onclick = async () => {
    for (const other of buttons) other.disabled = true;
    await fetch('/' + button.dataset.action, {method: 'POST'});
  };
}
poll();
</script>"""

OUTCOMES = {"approve": "AUTHORIZED", "cancel": "CANCELLED", "expire": "REFUSED"}


class Gateway(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def setup(self):
        super().setup()
        self.connection.settimeout(3)

    def reply(self, code, body=b"", *, mime="text/html", location=None):
        self.send_response(code)
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
                         "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")
        if location:
            self.send_header("Location", location)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def local(self):
        return self.headers.get("Host") == f"127.0.0.1:{self.server.server_port}"

    def do_GET(self):
        with self.server.lock:
            if not self.local() or self.server.state == "NEW":
                return self.reply(404)
            if self.path == "/checkout":
                self.server.events.append("checkout")
                return self.reply(200, PAGE)
            if self.path != "/status":
                return self.reply(404)
            status = self.server.state
            if self.server.events[-1] != status:
                self.server.events.append(status)
            data = {"status": status}
            if status != "PENDING":
                data["redirectUrl"] = (f"/result?StatusCode={status}&pwsStatus={status}"
                                       f"&transactionId={self.server.reference}")
            return self.reply(200, json.dumps(data).encode(), mime="application/json")

    def do_POST(self):
        if not self.local() or self.headers.get("Transfer-Encoding"):
            return self.reply(400)
        size = self.headers.get("Content-Length", "0")
        if not size.isdecimal() or len(size) > 3 or int(size) > 256:
            return self.reply(400)
        body = self.rfile.read(int(size))
        with self.server.lock:
            if self.path == "/order":
                expected = {b"CountryCode": [b"BR"], b"PaymentRef": [self.server.reference.encode()]}
                try:
                    fields = parse_qs(body, keep_blank_values=True, strict_parsing=True)
                except (UnicodeError, ValueError):
                    return self.reply(400)
                if fields != expected:
                    return self.reply(400)
                if self.server.state != "NEW":
                    return self.reply(409)
                self.server.state = "PENDING"
                self.server.events.append("order")
                return self.reply(302, location="/checkout")
            action = self.path.removeprefix("/")
            if self.headers.get("Origin") != f"http://127.0.0.1:{self.server.server_port}":
                return self.reply(403)
            if action not in OUTCOMES or body:
                return self.reply(400)
            if self.server.state != "PENDING":
                return self.reply(409)
            self.server.state = OUTCOMES[action]
            self.server.events.append(action)
            return self.reply(204)


@contextmanager
def gateway():
    with ThreadingHTTPServer(("127.0.0.1", 0), Gateway) as server:
        server.reference = "pix-" + secrets.token_hex(12)
        server.state = "NEW"
        server.events = []
        server.lock = threading.Lock()
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline", action="store_true", help="Restrict the app to the listener port")
    parser.add_argument("--cli", type=Path, default=Path(os.environ.get("APPSIM_CLI", ROOT / "target/debug/appsim")))
    parser.add_argument("--profile", choices=["iphone-17-pro", "iphone-15-pro"], default="iphone-17-pro")
    args = parser.parse_args()
    with gateway() as server, configured(server.server_port, server.reference) as app:
        with tempfile.TemporaryDirectory(dir=ROOT / "build") as home:
            command = [str(args.cli.resolve()), "run", str(app), "--profile", args.profile, "--language", "pt-BR"]
            if args.offline:
                command.extend(["--offline", "--allow-loopback", str(server.server_port)])
            result = subprocess.run(command, env=dict(os.environ, APPSIM_RUST_ROOT=home))
            print("Local checkout state", server.state)
            return result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
