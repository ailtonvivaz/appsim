"""Check WebKit resource loads with two independent loopback destinations."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import plistlib
import shutil
import tempfile
import threading
import unittest

from lifecycle import EngineCase, ROOT, until


class Listener(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Page)
        self.connections = 0
        self.paths = []
        self.origin = f"127.0.0.1:{self.server_port}"

    def get_request(self):
        request = super().get_request()
        self.connections += 1
        return request


class Page(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.paths.append(self.path)
        body = b""
        if self.path == "/start":
            other = self.server.other
            # Wait for frames, images and both fetches to finish before
            # reporting completion. A blocked request can reject its promise.
            body = f"""<!doctype html>
                <img src="http://{other}/image"><img src="/redirect">
                <iframe src="http://{other}/frame"></iframe>
                <script>
                const socket = new Promise(resolve => {{
                    const ws = new WebSocket('ws://{other}/socket');
                    ws.onerror = ws.onclose = resolve;
                }});
                const tasks = [socket, fetch('/allowed'), fetch('http://{other}/fetch')];
                addEventListener('load', async () => {{
                    await Promise.allSettled(tasks);
                    fetch('/done');
                }});
                </script>""".encode()
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", f"http://{self.server.other}/redirected")
        else:
            self.send_response(200)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


@contextmanager
def listener():
    with Listener() as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(timeout=5)


class WebPolicy(EngineCase):
    def check_resources(self, offline):
        with listener() as local, listener() as other, tempfile.TemporaryDirectory(dir=ROOT / "build") as tmp:
            local.other = other.origin
            app = Path(tmp) / "Counter.app"
            shutil.copytree(ROOT / "build/fixtures/web/Counter.app", app)
            config = app / "Info.plist"
            info = plistlib.loads(config.read_bytes())
            info["FixtureWebPort"] = local.server_port
            config.write_bytes(plistlib.dumps(info))
            build = self.client.manage("inspect", args={"path": str(app)})["build"]
            args = dict(path=str(app), build=build, name="resources", offline=offline)
            if offline:
                args["loopback_port"] = local.server_port
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
            self.assertEqual(run.call("hello")["loopback_port"], args.get("loopback_port"))
            until(lambda: "/done" in local.paths, timeout=12)
            self.assertTrue({"/start", "/redirect", "/allowed"}.issubset(local.paths), local.paths)
            if offline:
                self.assertEqual(other.paths, [])
                self.assertEqual(other.connections, 0)
            else:
                expected = {"/image", "/frame", "/redirected", "/fetch", "/socket"}
                self.assertTrue(expected.issubset(other.paths), other.paths)

    def test_regular_page_reaches_both_listeners(self):
        self.check_resources(offline=False)

    def test_loopback_policy_survives_removing_app_rules(self):
        self.check_resources(offline=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
