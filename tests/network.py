"""Exercise the launcher's network policy against owned loopback listeners."""

import errno
from http.server import BaseHTTPRequestHandler
from pathlib import Path
import plistlib
import secrets
import shutil
import socket
from socketserver import ThreadingTCPServer
import tempfile
import threading
import unittest

from lifecycle import ROOT, EngineCase, EngineError, node, until


class Echo(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        with self.server.lock:
            self.server.paths.append(self.path)
        body = self.path.removeprefix("/").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


class Listener(ThreadingTCPServer):
    # Bind numeric loopback addresses directly, without name resolution.
    def __init__(self, version, port=0):
        self.address_family = socket.AF_INET6 if version == 6 else socket.AF_INET
        self.lock = threading.Lock()
        self.accepts = 0
        self.paths = []
        super().__init__(("::1" if version == 6 else "127.0.0.1", port), Echo)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(3)
        with self.lock:
            self.accepts += 1
        return connection, address

    def observations(self):
        with self.lock:
            return self.accepts, list(self.paths)


def pair():
    # Reserve the same numeric port for both protocol families. A port free
    # in IPv4 may already have a listener in IPv6. Never contact that process.
    for _ in range(10):
        first = Listener(4)
        try:
            second = Listener(6, first.server_address[1])
        except OSError as error:
            if error.errno in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL):
                return {4: first}
            first.server_close()
            if error.errno != errno.EADDRINUSE:
                raise
        else:
            return {4: first, 6: second}
    raise AssertionError("Could not reserve a common loopback port")


class Network(EngineCase):
    def setUp(self):
        super().setUp()
        self.servers = []
        self.ports = []
        for _ in range(2):
            servers = pair()
            self.servers.append(servers)
            self.ports.append(servers[4].server_address[1])
            for server in servers.values():
                self.addCleanup(server.server_close)
                thread = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
                thread.start()
                self.addCleanup(thread.join, 5)
                self.addCleanup(server.shutdown)
        self.assertNotEqual(*self.ports)
        self.assertEqual(self.servers[0].keys(), self.servers[1].keys())
        self.ipv6 = 6 in self.servers[0]

        # Engine state and the app input must be disjoint. Only the test's
        # temporary input receives listener coordinates, before inspection.
        temp = tempfile.TemporaryDirectory(prefix="local-network-", dir=ROOT / "build")
        self.addCleanup(temp.cleanup)
        app = Path(temp.name) / "Network.app"
        shutil.copytree(ROOT / "build/fixtures/network/Network.app", app)
        path = app / "Info.plist"
        info = plistlib.loads(path.read_bytes())
        info.update(FixturePorts=self.ports, FixtureIPv6=self.ipv6)
        path.write_bytes(plistlib.dumps(info))
        manifest = self.client.manage("inspect", args={"path": str(app)})
        self.app = {"path": str(app), "build": manifest["build"]}

    def launch_network(self, **policy):
        args = dict(self.app, name=secrets.token_hex(5), **policy)
        return self.track(self.client.manage("launch", args=args, ticket=self.client.reserve()))

    def exercise(self, offline, allowed=None):
        policy = {"offline": offline}
        if allowed is not None:
            policy["loopback_port"] = self.ports[allowed]
        run = self.launch_network(**policy).ready()
        for report in (run.call("hello"), run.manage("status")):
            self.assertIs(report["offline"], offline)
            self.assertEqual(report["loopback_port"], policy.get("loopback_port"))
        self.assertEqual(node(run.call("tree"), "state")["label"], "Ready")
        self.assertTrue(run.tap("probe")["dispatched"])
        until(lambda: node(run.call("tree"), "state")["label"] == "Finished", timeout=10)
        tree = run.call("tree")
        for index, listeners in enumerate(self.servers):
            for family, listener in listeners.items():
                with self.subTest(ip=family, port_index=index, offline=offline, allowed=allowed):
                    suffix = f"{family}-{index}"
                    tcp = node(tree, f"tcp-{suffix}")["label"]
                    http = node(tree, f"http-{suffix}")["label"]
                    if not offline or index == allowed:
                        self.assertEqual(tcp, "Connected")
                        self.assertEqual(http, "Received")
                        # Raw TCP closes after the handshake. HTTP additionally
                        # supplies the expected path and verifies the body.
                        until(lambda: listener.observations()[0] >= 2)
                        self.assertEqual(listener.observations()[1], [f"/http-{suffix}"])
                    else:
                        self.assertEqual(listener.observations(), (0, []))
                        self.assertEqual(tcp, "Denied")
                        self.assertRegex(http, r"^HTTP error -?[0-9]+$")
        if not self.ipv6:
            with self.subTest(ip=6):
                self.skipTest("IPv6 loopback is unavailable on this host")

    def test_local_positive_control(self):
        self.exercise(offline=False)

    def test_offline_blocks_both_ports(self):
        self.exercise(offline=True)

    def test_offline_allows_only_requested_port(self):
        self.exercise(offline=True, allowed=1)

    def test_invalid_loopback_policy(self):
        for port in (None, 0, -1, 65536, True, 3.5, str(self.ports[0])):
            with self.subTest(port=port), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.launch_network(offline=True, loopback_port=port)
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            self.launch_network(offline=False, loopback_port=self.ports[0])
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            self.launch_network(loopback_port=self.ports[0])


if __name__ == "__main__":
    unittest.main(verbosity=2)
