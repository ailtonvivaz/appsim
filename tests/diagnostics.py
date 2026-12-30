"""Synthetic diagnostics, including a blocked main queue and a signaled exit."""

import json
import signal
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, Run, node, until


CANARY = "diagnostics-private-canary"
LEVELS = ("debug", "info", "warning", "error", "fault")
READS = ("diagnostics", "diagnostic_logs")
APP_BATCH = [
    ("debug", "network_started"),
    ("info", "action"),
    ("warning", "network_retry"),
    ("error", "network_failed"),
    ("fault", "failure"),
    ("debug", "operation_cancelled"),
]


class LiveDiagnostics(EngineCase):
    def start(self, enabled=True, previous=None, **options):
        args = dict(self.inspect("diagnostics"), history=True, offline=True, **options)
        if enabled:
            args["diagnostics"] = True
        ticket = self.client.reserve()
        if previous is None:
            target = self.client.manage("launch", args=args, ticket=ticket)
        else:
            previous.disconnect()
            previous.manage("stop")
            self.client.wait(previous.target, lambda s: s["stage"] == "exited")
            until(previous.observer.gone)
            del args["name"]
            target = previous.manage("relaunch", args=args, ticket=ticket)
            self.runs.remove(previous)
        run = self.track(target).ready()
        hello = run.call("hello")
        self.assertIs(hello["offline"], True)
        for cmd in READS:
            self.assertEqual(cmd in hello["commands"], enabled)
        self.assertIs(hello.get("diagnostics", False), enabled)
        if enabled:
            self.assertEqual(hello["fidelity"]["diagnostics"], "process_sample")
        if previous is not None:
            self.assertEqual(run.target["instance"], previous.target["instance"])
            self.assertNotEqual(run.target["generation"], previous.target["generation"])
        return run

    def sample(self, run):
        sample = run.call("diagnostics")
        numbers = {"elapsed_ms", "cpu_user_us", "cpu_system_us", "resident_bytes", "footprint_bytes",
                   "frame_ticks", "frame_window_ms", "frame_window_ticks", "main_delay_ms",
                   "stalls", "longest_stall_ms", "sequence"}
        self.assertEqual(set(sample), numbers | {"frame_source", "main_state"})
        for key in numbers:
            self.assertIs(type(sample[key]), int)
            self.assertGreaterEqual(sample[key], 0)
        self.assertGreater(sample["sequence"], 0)
        self.assertGreater(sample["resident_bytes"], 0)
        self.assertGreater(sample["footprint_bytes"], 0)
        self.assertEqual(sample["frame_source"], "display_link")
        self.assertEqual(sample["frame_window_ms"], min(1000, sample["elapsed_ms"]))
        self.assertLessEqual(sample["frame_window_ticks"], min(sample["frame_ticks"], 256))
        self.assertIn(sample["main_state"], ("starting", "responsive", "stalled"))
        if sample["main_state"] == "stalled":
            self.assertGreaterEqual(sample["main_delay_ms"], 500)
            self.assertGreaterEqual(sample["longest_stall_ms"], sample["main_delay_ms"])
        return sample

    def page(self, run, **args):
        page = run.call("diagnostic_logs", args)
        self.assertNotIn(CANARY, json.dumps(page))
        self.assertEqual(set(page), {"level", "oldest", "newest", "next", "more", "partial",
                                     "overwritten", "expired", "entries", "sequence"})
        self.assertEqual(page["level"], args.get("level", "debug"))
        self.assertIs(page["partial"], True)
        self.assertIs(type(page["more"]), bool)
        self.assertGreater(page["sequence"], 0)
        lost = page["overwritten"] + page["expired"]
        self.assertLessEqual(page["newest"] - lost, 256)
        self.assertEqual(page["oldest"], lost + 1 if page["newest"] > lost else 0)
        limit, after = args.get("limit", 64), args.get("after", 0)
        entries = page["entries"]
        self.assertLessEqual(len(entries), limit)
        if page["more"]:
            self.assertEqual(len(entries), limit)
            self.assertEqual(page["next"], entries[-1]["id"])
            self.assertLess(page["next"], page["newest"])
        else:
            self.assertEqual(page["next"], max(page["newest"], after))
        previous, elapsed = after, 0
        for entry in entries:
            self.assertEqual(set(entry), {"id", "source", "event", "level", "elapsed_ms"})
            self.assertIn(entry["source"], ("agent", "app"))
            self.assertGreaterEqual(LEVELS.index(entry["level"]), LEVELS.index(page["level"]))
            self.assertGreaterEqual(entry["elapsed_ms"], elapsed)
            self.assertGreater(entry["id"], previous)
            self.assertGreaterEqual(entry["id"], page["oldest"])
            self.assertLessEqual(entry["id"], page["newest"])
            previous, elapsed = entry["id"], entry["elapsed_ms"]
        return page

    def press(self, run, identifier, label):
        self.assertTrue(run.tap(identifier)["dispatched"])
        self.assertEqual(node(run.call("tree"), "state")["label"], label)

    def test_opt_in_and_driver_access(self):
        args = self.inspect("diagnostics")
        for offline, value in ((False, "yes"), (True, None), (True, 1), (True, "true"),
                               (True, []), (True, {})):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                fields = dict(args, offline=offline, diagnostics=value)
                self.track(self.client.manage("launch", args=fields, ticket=ticket))
            self.client.manage("cancel", ticket=ticket)
        disabled = self.start(enabled=False)
        for cmd in READS:
            with self.assertRaisesRegex(EngineError, "^unsupported$"):
                disabled.call(cmd)
        run = self.start()
        self.assertNotIn("console", run.call("hello")["commands"])
        for cmd in READS:
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call(cmd, {"raw": True})
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call(cmd, ticket=ticket)
            self.client.manage("cancel", ticket=ticket)
        for fields in ({"after": None}, {"after": -1}, {"limit": 0}, {"limit": 65},
                       {"limit": True}, {"limit": 1.5}, {"level": "warn"}, {"level": {"debug": None}}):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                run.call("diagnostic_logs", fields)
        for role in ("observer", "driver"):
            grant = run.manage("grant", args={"role": role})
            peer = Run(Client(CLI, grant["auth"]), run.target, self.root)
            try:
                if role == "observer":
                    for cmd in READS:
                        with self.assertRaisesRegex(EngineError, "^denied$"):
                            peer.call(cmd)
                else:
                    self.sample(peer)
                    self.assertTrue(self.page(peer)["entries"])
            finally:
                peer.disconnect()

    def test_filtered_events_are_closed_and_keep_console_redaction(self):
        run = self.start(console_level="fault")
        start = self.page(run)
        self.assertIn("ready", [entry["event"] for entry in start["entries"]])
        cursor = start["next"]
        self.press(run, "emit", "Emitted")
        for index, level in enumerate(LEVELS):
            expected = [(severity, name) for severity, name in APP_BATCH if LEVELS.index(severity) >= index]
            page = self.page(run, level=level, after=cursor)
            actual = [(e["level"], e["event"]) for e in page["entries"] if e["source"] == "app"]
            self.assertEqual(actual, expected)
            self.assertEqual(self.page(run, level=level, after=page["next"])["entries"], [])
        first = self.page(run, level="error", limit=1, after=cursor)
        self.assertTrue(first["more"])
        self.assertEqual(first["entries"][0]["event"], "network_failed")
        last = self.page(run, level="error", limit=1, after=first["next"])
        self.assertFalse(last["more"])
        self.assertEqual(last["entries"][0]["event"], "failure")
        self.assertGreater(last["next"], last["entries"][0]["id"])
        self.assertEqual(self.page(run, after=2**64 - 1)["next"], 2**64 - 1)

        def redacted():
            console = run.call("console")
            self.assertNotIn(CANARY, json.dumps(console))
            return any(e["event"] == "redacted" and e["source"] == "stderr" for e in console["entries"])

        until(redacted)
        for report in (run.manage("history"), run.manage("status")):
            self.assertNotIn(CANARY, json.dumps(report))
        for path in self.root.glob("registry.sqlite*"):
            self.assertFalse(CANARY.encode() in path.read_bytes(), path.name)

    def test_eviction_reconnect_sibling_and_generation_boundaries(self):
        run = self.start()
        sibling = self.start()
        self.press(run, "burst", "Sent")
        first = self.page(run, limit=64)
        self.assertGreaterEqual(first["overwritten"], 64)
        run.disconnect()
        self.assertEqual(self.page(run, limit=64)["entries"], first["entries"])
        ids, after = [], 0
        while True:
            page = self.page(run, limit=64, after=after)
            ids.extend(e["id"] for e in page["entries"])
            if not page["more"]:
                break
            after = page["next"]
        self.assertEqual(ids, list(range(first["oldest"], first["newest"] + 1)))
        self.assertEqual(len(ids), 256)
        self.assertFalse(self.page(sibling, level="error")["entries"])
        fresh = self.start(previous=run)
        self.assertEqual(self.page(fresh)["overwritten"], 0)
        self.assertEqual(self.page(fresh, level="error")["entries"], [])

    def test_process_work_and_display_callback_provenance(self):
        run = self.start()
        until(lambda: self.sample(run)["main_state"] == "responsive")
        before = self.sample(run)
        self.press(run, "work", "Allocated")
        until(lambda: self.sample(run)["frame_ticks"] > before["frame_ticks"])
        after = self.sample(run)
        self.assertGreater(after["sequence"], before["sequence"])
        self.assertGreater(after["elapsed_ms"], before["elapsed_ms"])
        self.assertGreater(after["cpu_user_us"] + after["cpu_system_us"],
                           before["cpu_user_us"] + before["cpu_system_us"])
        self.assertGreater(after["footprint_bytes"], before["footprint_bytes"])
        self.assertGreater(after["frame_window_ticks"], 0)

    def test_worker_reports_stall_and_recovery(self):
        run = self.start()
        until(lambda: self.sample(run)["main_state"] == "responsive")
        initial = self.sample(run)
        start = self.page(run)["next"]
        self.assertTrue(run.tap("stall")["dispatched"])

        # The tap first inspects the tree, then queues the action. A busy Mac
        # can legitimately delay a probe during that work. Bracket the actual
        # two-second block with the fixture's own journal markers.
        def action_id():
            return next((e["id"] for e in self.page(run, after=start)["entries"]
                         if e["source"] == "app" and e["event"] == "action"), None)

        until(action_id)
        cursor = action_id()
        baseline = self.sample(run)
        until(lambda: self.sample(run)["main_state"] == "stalled")
        stalled = self.sample(run)
        self.assertEqual(stalled["main_state"], "stalled")
        self.assertGreater(stalled["stalls"], initial["stalls"])
        expected = baseline["stalls"] + (baseline["main_state"] != "stalled")
        self.assertEqual(stalled["stalls"], expected)
        events = self.page(run, after=cursor)["entries"]
        self.assertEqual([e["event"] for e in events if e["event"].startswith("main_")],
                         ["main_stalled"])
        self.assertNotIn("render_completed", [e["event"] for e in events])
        until(lambda: self.sample(run)["main_state"] == "responsive")
        recovered = self.sample(run)
        self.assertEqual(recovered["stalls"], stalled["stalls"])
        self.assertGreaterEqual(recovered["longest_stall_ms"], stalled["main_delay_ms"])
        self.assertEqual(node(run.call("tree"), "state")["label"], "Recovered")
        events = self.page(run, after=cursor)["entries"]
        self.assertEqual([e["event"] for e in events
                          if e["event"].startswith("main_") or e["event"] == "render_completed"],
                         ["main_stalled", "render_completed", "main_recovered"])

    def test_signaled_exit_has_terminal_metadata_without_text(self):
        run = self.start()
        self.press(run, "emit", "Emitted")
        self.sample(run)
        self.assertTrue(run.tap("crash")["dispatched"])
        final = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        self.assertEqual(final["exit_kind"], "signaled")
        self.assertEqual(final["exit"]["signal"], int(signal.SIGKILL))
        self.assertIs(final["exit"]["forced"], False)
        self.assertNotIn(CANARY, json.dumps(final))
        until(run.observer.gone)


if __name__ == "__main__":
    unittest.main()
