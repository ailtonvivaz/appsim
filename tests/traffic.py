"""Aggregate data-task observations against owned numeric loopback listeners."""
from http.server import BaseHTTPRequestHandler
import threading
import unittest

import network
from lifecycle import EngineError, node, until


class HeldReply(BaseHTTPRequestHandler):
    """Delay only the fixture server's response to expose an in-flight read."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.entered.set()
        if not self.server.release.wait(2):
            return
        body = self.server.payload
        self.send_response(self.server.status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


class Traffic(unittest.TestCase):
    fields = {
        "started", "in_flight", "completed", "failed", "http_responses",
        "http_errors", "bytes_received", "bytes_sent", "duration_ms",
    }

    def setUp(self):
        # Share the listener allocation, private bundle copy and teardown from
        # the network policy suite without inheriting its test methods.
        self.fixture = network.Network()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.setUp()
        self.addCleanup(self.fixture.tearDown)
        for index, servers in enumerate(self.fixture.servers):
            for family, server in servers.items():
                server.entered = threading.Event()
                server.release = threading.Event()
                self.addCleanup(server.release.set)
                server.payload = f"http-{family}-{index}".encode()
                server.status = 503 if index else 200
                server.RequestHandlerClass = HeldReply

    def totals(self, run):
        reply = run.call("traffic")
        self.assertEqual(set(reply), self.fields | {"available", "partial", "geometry", "sequence"})
        self.assertIs(reply["partial"], True)
        self.assertIs(reply["available"], True)
        counts = {key: reply[key] for key in self.fields}
        for value in counts.values():
            self.assertIs(type(value), int)
            self.assertGreaterEqual(value, 0)
        self.assertEqual(counts["started"], counts["in_flight"] + counts["completed"])
        self.assertLessEqual(counts["failed"], counts["completed"])
        self.assertLessEqual(counts["http_errors"], counts["http_responses"])
        self.assertLessEqual(counts["http_responses"], counts["completed"])
        return counts

    def exercise(self, run, index):
        allowed = self.fixture.servers[index]
        n = len(allowed)
        self.assertTrue(run.tap("probe")["dispatched"])
        try:
            for listener in allowed.values():
                self.assertTrue(listener.entered.wait(2))
            active = self.totals(run)
            self.assertEqual(active["started"], 2 * n)
            self.assertGreaterEqual(active["in_flight"], n)
        finally:
            for listener in allowed.values():
                listener.release.set()

        until(lambda: node(run.call("tree"), "state")["label"] == "Finished", timeout=10)
        until(lambda: self.totals(run)["completed"] == 2 * n)
        counts = self.totals(run)
        self.assertEqual(counts["in_flight"], 0)
        self.assertEqual(counts["failed"], n)
        self.assertEqual(counts["http_responses"], n)
        self.assertEqual(counts["http_errors"], n if index else 0)
        self.assertEqual(counts["bytes_received"], sum(len(s.payload) for s in allowed.values()))
        self.assertGreater(counts["duration_ms"], 0)
        tree = run.call("tree")
        for family in allowed:
            # TCP probes have no effect on the URLSession counters. Transport
            # errors and HTTP status failures still reach the original app.
            self.assertEqual(node(tree, f"tcp-{family}-{index}")["label"], "Connected")
            self.assertEqual(node(tree, f"http-{family}-{index}")["label"],
                             "Invalid response" if index else "Received")
            self.assertRegex(node(tree, f"http-{family}-{1-index}")["label"], r"^HTTP error -?\d+$")
        run.disconnect()
        self.assertEqual(self.totals(run), counts)
        return counts

    def test_isolated_data_tasks_and_http_errors(self):
        first, second = [self.fixture.launch_network(offline=True, loopback_port=port).ready()
                         for port in self.fixture.ports]
        empty = dict.fromkeys(self.fields, 0)
        self.assertEqual(self.totals(first), empty)
        with self.assertRaisesRegex(EngineError, "^invalid_request$"):
            first.call("traffic", {"reset": True})
        first_counts = self.exercise(first, 0)
        self.assertEqual(self.totals(second), empty)
        self.exercise(second, 1)
        self.assertEqual(self.totals(first), first_counts)


if __name__ == "__main__":
    unittest.main(verbosity=2)
