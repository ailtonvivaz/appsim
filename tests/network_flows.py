"""Opt-in HTTP diagnostics and a non-forwarding loopback proxy fixture."""

from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler
import base64
import json
from pathlib import Path
import plistlib
import secrets
import shutil
from socketserver import ThreadingTCPServer
import tempfile
import threading
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, EngineError, Run, node, until


class Stub(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.do_GET()

    def do_GET(self):
        # A proxy request terminates here too. Never resolve or forward it.
        with self.server.lock:
            self.server.seen.append((self.path, self.headers.get("X-Appsim-Proxy")))
        body = b'{"state":"approved","secret":"hidden-response"}'
        if self.path.startswith("/large/"):
            body = body.ljust(70000, b" ")
        hidden = self.path.startswith("/hidden/")
        binary = self.path.startswith("/binary/")
        self.send_response(422 if hidden else 200)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/octet-stream" if binary else "application/json")
        self.send_header("X-Response", "hidden-header")
        if not hidden:
            self.send_header("X-Appsim-Preview", "fixture-v1")
        self.end_headers()
        self.wfile.write(body)


class Listener(ThreadingTCPServer):
    daemon_threads = True
    request_queue_size = 32

    def __init__(self):
        self.lock = threading.Lock()
        self.seen = []
        super().__init__(("127.0.0.1", 0), Stub)

    def get_request(self):
        conn, peer = super().get_request()
        conn.settimeout(4)
        return conn, peer


class NetworkFlows(EngineCase):
    def setUp(self):
        super().setUp()
        self.server = Listener()
        self.addCleanup(self.server.server_close)
        thread = threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5)
        self.addCleanup(self.server.shutdown)
        self.port = self.server.server_address[1]
        temp = tempfile.TemporaryDirectory(prefix="appsim-flows-", dir=ROOT / "build")
        self.addCleanup(temp.cleanup)
        app = Path(temp.name) / "NetworkFlows.app"
        shutil.copytree(ROOT / "build/fixtures/network-flows/NetworkFlows.app", app)
        path = app / "Info.plist"
        info = plistlib.loads(path.read_bytes())
        info["FixturePort"] = self.port
        path.write_bytes(plistlib.dumps(info))
        manifest = self.client.manage("inspect", args={"path": str(app)})
        self.app = dict(path=str(app), build=manifest["build"])

    def start(self, previous=None, selected_port=None, connected=False, **options):
        args = dict(self.app, offline=not connected, **options)
        if not connected:
            args["loopback_port"] = selected_port or self.port
        if previous:
            previous.disconnect()
            previous.manage("stop")
            self.client.wait(previous.target, lambda status: status["stage"] == "exited")
            until(previous.observer.gone)
            target = previous.manage("relaunch", args=args, ticket=self.client.reserve())
            self.runs.remove(previous)
            self.assertEqual(target["instance"], previous.target["instance"])
            self.assertNotEqual(target["generation"], previous.target["generation"])
        else:
            args["name"] = secrets.token_hex(5)
            target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        run = self.track(target).ready()
        hello = run.call("hello")
        for flag in ("capture_network", "loopback_proxy"):
            if options.get(flag):
                self.assertIs(hello[flag], True)
            else:
                self.assertNotIn(flag, hello)
        for command in ("network_flows", "network_flow"):
            self.assertEqual(command in hello["commands"], bool(options.get("capture_network")))
        if options.get("capture_network"):
            self.assertEqual(hello["fidelity"]["network_flows"], "partial")
        if options.get("loopback_proxy"):
            self.assertEqual(hello["fidelity"]["loopback_proxy"], "fixture_http")
        return run

    def act(self, run, action, expected=None):
        self.assertIs(run.tap(action)["dispatched"], True)
        state = lambda: node(run.call("tree"), "state")["label"]
        want = expected or f"Done {action}"
        until(lambda: state() in (want, "Error"), timeout=15)
        self.assertEqual(state(), want)

    def page(self, run, **args):
        page = run.call("network_flows", args)
        self.assertEqual(set(page), {"sequence", "partial", "oldest", "next", "more",
                                     "overwritten", "expired", "entries"})
        self.assertIs(page["partial"], True)
        self.assertIs(type(page["more"]), bool)
        self.assertGreater(page["sequence"], 0)
        self.assertLessEqual(len(page["entries"]), args.get("limit", 16))
        first = max(args.get("after", 0) + 1, page["oldest"])
        for index, entry in enumerate(page["entries"], first):
            self.assertEqual(set(entry), {"id", "elapsed_ms", "duration_ms", "method", "status",
                                          "failed", "request_bytes", "response_bytes"})
            self.assertEqual(entry["id"], index)
            self.assertLessEqual(entry["duration_ms"], entry["elapsed_ms"])
            self.assertIs(entry["failed"], False)
        return page

    def detail(self, run, identifier):
        reply = run.call("network_flow", {"id": identifier})
        self.assertEqual(set(reply), {"sequence", "partial", "flow"})
        self.assertIs(reply["partial"], True)
        self.assertGreater(reply["sequence"], 0)
        if reply["flow"] is not None:
            self.assertEqual(reply["flow"]["summary"]["id"], identifier)
            self.assertNotRegex(json.dumps(reply["flow"]["summary"]).lower(), "hidden|secret|http:")
        return reply["flow"]

    def test_launch_admission_and_disabled_capture_keep_legacy_traffic(self):
        for flag in ("capture_network", "loopback_proxy"):
            for policy in ({"offline": True}, {"offline": False, "loopback_port": self.port},
                           {"loopback_port": self.port}, {}):
                if flag == "capture_network" and "loopback_port" not in policy:
                    continue
                args = dict(self.app, name=secrets.token_hex(5), **policy)
                args[flag] = True
                ticket = self.client.reserve()
                with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                    self.client.manage("launch", args=args, ticket=ticket)
                self.client.manage("cancel", ticket=ticket)
        run = self.start()
        self.act(run, "preview")
        until(lambda: run.call("traffic")["completed"] == 1)
        self.assertEqual(run.call("traffic")["http_responses"], 1)
        for cmd, args in (("network_flows", {}), ("network_flow", {"id": 1})):
            with self.assertRaisesRegex(EngineError, "^unsupported$"):
                run.call(cmd, args)

    def test_connected_http_capture_and_opt_out(self):
        active = self.start(connected=True, capture_network=True, history=True)
        disabled = self.start(connected=True)
        hello = active.call("hello")
        self.assertFalse(hello["offline"])
        self.assertIsNone(hello["loopback_port"])
        self.assertEqual(hello["fidelity"]["network_capture"]["body_limit"], 65536)
        self.assertNotIn("network_capture", disabled.call("hello")["fidelity"])
        for index, action in enumerate(["ordinary", "preview", "hidden", "large", "ordinary"], 1):
            failed = index == 5
            if failed:
                self.server.shutdown()
                self.server.server_close()
            for run in (disabled, active):
                run.manage("renew", ticket=self.client.reserve())
                self.act(run, action, "Error" if failed else None)
            for cmd, args in [("network_flows", {}), ("network_flow", {"id": index})]:
                with self.assertRaisesRegex(EngineError, "^unsupported$"):
                    disabled.call(cmd, args)
            until(lambda: active.call("network_flows")["next"] == index)
            flow = self.detail(active, index)
            summary, http = flow["summary"], flow["http"]
            method = "GET" if action == "ordinary" else "POST"
            self.assertEqual(http["url"], f"http://127.0.0.1:{self.port}/{action}/hidden-segment?secret=q0")
            self.assertFalse(http["url_truncated"])
            self.assertEqual(http["method"], method)
            self.assertEqual(summary["method"], method)
            self.assertEqual(summary["status"], 0 if failed else 422 if action == "hidden" else 200)
            self.assertEqual(summary["failed"], failed)
            self.assertEqual(http["error_code"] != 0, failed)
            self.assertLessEqual(0, summary["duration_ms"])
            self.assertLessEqual(summary["duration_ms"], summary["elapsed_ms"])
            request, response = http["request"], http["response"]
            for part in [request, response]:
                self.assertFalse(part["headers_truncated"])
            payload = b'{"state":"pending","secret":"hidden-request"}' if method == "POST" else b""
            self.assertEqual(base64.b64decode(request["body_base64"]), payload)
            self.assertEqual(summary["request_bytes"], len(payload))
            self.assertFalse(request["body_truncated"])
            if method == "POST":
                self.assertEqual({k.lower():v for k,v in request["headers"].items()}["x-diagnostic"], "hidden-header")
            if failed:
                self.assertFalse(response["headers"])
                self.assertFalse(response["body_base64"])
                self.assertEqual(summary["response_bytes"], 0)
            else:
                headers = {k.lower():v for k,v in response["headers"].items()}
                self.assertEqual(headers["x-response"], "hidden-header")
                body = b'{"state":"approved","secret":"hidden-response"}'
                if action == "large":
                    body = body.ljust(70000, b" ")
                self.assertEqual(summary["response_bytes"], len(body))
                self.assertEqual(int(headers["content-length"]), len(body))
                self.assertEqual(base64.b64decode(response["body_base64"]), body[:65536])
                self.assertEqual(response["body_truncated"], len(body) > 65536)
        self.assertNotRegex(json.dumps([active.manage("history"), active.manage("status")]),
                            "hidden-segment|hidden-header|hidden-request|hidden-response")

    def test_connected_local_adapters(self):
        flags = dict(synthetic_camera=True, synthetic_microphone=True, synthetic_biometrics=True,
                     simulated_clock=True, synthetic_motion=True, synthetic_bluetooth=True,
                     synthetic_notifications=True, sample_libraries=True, diagnostics=True,
                     capture_audio=True, inspect_data=True, capture_network=True)
        run = self.start(connected=True, **flags)
        hello = run.call("hello")
        self.assertIs(hello["supports_connected_simulation"], True)
        for flag in flags:
            self.assertIs(hello[flag], True)
        for cmd in ("camera_source", "microphone_source"):
            self.assertTrue(run.call(cmd, {"source":"off"}, self.client.reserve())["dispatched"])
        self.assertEqual(run.call("camera")["source"], 0)
        self.assertEqual(run.call("microphone")["source"], "off")

    def test_bounded_fixture_preview_remains_backwards_compatible(self):
        run = self.start(capture_network=True)
        self.assertEqual(self.page(run)["entries"], [])
        for identifier, action in enumerate(
                ("ordinary", "preview", "hidden", "binary", "large", "private"), 1):
            self.act(run, action)
            until(lambda: self.page(run)["next"] == identifier)
            flow = self.detail(run, identifier)
            summary = flow["summary"]
            self.assertEqual(summary, self.page(run)["entries"][-1])
            self.assertEqual(summary["method"], "GET" if action == "ordinary" else "POST")
            self.assertEqual(summary["status"], 422 if action == "hidden" else 200)
            self.assertGreater(summary["response_bytes"], 0)
            expected = None if action in ("ordinary", "private") else {"state": "pending"}
            self.assertEqual(flow["request"]["preview"], expected)
            expected = {"state": "approved"} if action == "preview" else None
            self.assertEqual(flow["response"]["preview"], expected)
            mime = "application/octet-stream" if action == "binary" else "application/json"
            self.assertEqual(flow["response"]["headers"], {"content_type": mime,
                                                           "content_encoding": "identity"})
            if action == "large":
                self.assertEqual(summary["response_bytes"], 70000)
        until(lambda: run.call("traffic")["completed"] == 6)
        self.assertEqual(run.call("traffic")["http_errors"], 1)
        self.assertIsNone(self.detail(run, 7))

    def test_capture_excludes_attempts_to_other_ports(self):
        with Listener() as selected:
            run = self.start(capture_network=True, selected_port=selected.server_address[1])
            self.act(run, "preview", expected="Error")
            until(lambda: run.call("traffic")["failed"] == 1)
            self.assertEqual(self.server.seen, [])
            self.assertEqual(self.page(run)["entries"], [])
            self.assertIsNone(self.detail(run, 1))

    def test_driver_reads_are_private_and_non_consuming(self):
        run = self.start(capture_network=True)
        self.act(run, "preview")
        with ExitStack() as stack:
            for role in ("observer", "driver"):
                auth = run.manage("grant", args={"role": role})["auth"]
                peer = Run(Client(CLI, auth), run.target, self.root)
                stack.callback(peer.disconnect)
                for cmd, args in (("network_flows", {}), ("network_flow", {"id": 1})):
                    if role == "observer":
                        with self.assertRaisesRegex(EngineError, "^denied$"):
                            peer.call(cmd, args)
                    else:
                        first, second = peer.call(cmd, args), run.call(cmd, args)
                        first.pop("sequence")
                        second.pop("sequence")
                        self.assertEqual(first, second)
        for cmd, cases in (
            ("network_flows", [{"limit": 0}, {"limit": 17}, {"after": -1}, {"raw": True}]),
            ("network_flow", [{}, {"id": 0}, {"id": True}, {"id": 1, "raw": True}]),
        ):
            for args in cases:
                with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                    run.call(cmd, args)
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call(cmd, {} if cmd == "network_flows" else {"id": 1}, ticket)
            self.client.manage("cancel", ticket=ticket)

    def test_overflow_paging_and_generation_isolation(self):
        first = self.start(capture_network=True)
        sibling = self.start(capture_network=True)
        self.act(first, "burst")
        until(lambda: self.page(first)["overwritten"] == 6)
        results = []
        for offset in (0, 22, 38, 54):
            page = self.page(first, after=offset)
            self.assertEqual((page["oldest"], page["expired"]), (7, 0))
            self.assertIs(page["more"], offset < 54)
            results.extend(item["id"] for item in page["entries"])
        self.assertEqual(results, list(range(7, 71)))
        self.assertIsNone(self.detail(first, 6))
        self.assertIsNotNone(self.detail(first, 7))
        self.assertEqual(self.page(first, after=70)["entries"], [])
        self.assertEqual(self.page(first, after=2**64 - 1)["next"], 2**64 - 1)
        self.assertEqual(self.page(sibling)["entries"], [])
        fresh = self.start(previous=first, capture_network=True)
        self.assertIsNone(self.detail(fresh, 7))
        self.act(fresh, "preview")
        self.assertEqual(self.page(fresh)["next"], 1)
        disabled = self.start(previous=fresh)
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.page(disabled)

    def test_explicit_proxy_is_local_and_separate_from_capture(self):
        disabled = self.start(capture_network=True)
        self.act(disabled, "proxy", expected="Proxy disabled")
        self.assertEqual(self.server.seen, [])
        enabled = self.start(loopback_proxy=True)
        self.act(enabled, "proxy")
        self.act(enabled, "ordinary")
        with self.server.lock:
            self.assertEqual(self.server.seen, [
                (f"http://192.0.2.1:{self.port}/proxy/hidden-segment?secret=q0", None),
                ("/ordinary/hidden-segment?secret=q0", None),
            ])
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            self.page(enabled)
        combined = self.start(loopback_proxy=True, capture_network=True)
        self.act(combined, "proxy")
        until(lambda: combined.call("traffic")["completed"] == 1)
        self.assertEqual(self.page(combined)["entries"], [])
        self.act(combined, "preview")
        self.assertEqual(self.detail(combined, 1)["response"]["preview"], {"state": "approved"})


if __name__ == "__main__":
    unittest.main(verbosity=2)
