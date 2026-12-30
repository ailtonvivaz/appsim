"""Exercise the silent Rust reader through its JSON lines example."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import subprocess
import unittest

from lifecycle import CLI, ROOT, Client, EngineCase, node, until


READER = Path(os.environ.get("APPSIM_READER", ROOT / "target/release/examples/reader")).resolve()


class SilentReader(EngineCase):
    def start(self, fixture="normal", **options):
        args = dict(self.inspect(fixture), offline=True, **options)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()

        def settled():
            tree = run.call("tree")
            return tree["nodes"] and not any(tree.get(k) for k in ("partial", "scrolling", "transitioning"))

        until(settled)
        return run

    @contextmanager
    def connect(self, run, role="driver"):
        client = Client(CLI, run.manage("grant", args={"role": role})["auth"])
        with subprocess.Popen([READER, CLI], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            def exchange(request):
                proc.stdin.write(json.dumps(request).encode() + b"\n")
                proc.stdin.flush()
                self.assertTrue(select.select([proc.stdout], [], [], 12)[0], "reader timeout")
                return json.loads(proc.stdout.readline())

            def call(cmd, error=None, **fields):
                result = exchange(dict(cmd=cmd, **fields))
                if error:
                    self.assertEqual(result, {"error": error})
                    return
                self.assertEqual(set(result), {"ok"}, result.get("error"))
                return result["ok"]

            try:
                self.assertEqual(exchange(dict(auth=client.auth, **run.target)), {"ok": {"ready": True}})
                yield call, client
            finally:
                proc.stdin.close()
                try:
                    self.assertEqual(proc.wait(timeout=6), 0)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    raise

    def rejected(self, call, client, reason):
        ticket = client.reserve()
        call("activate", ticket=ticket, error=reason)
        self.assertEqual(client.manage("operation", ticket=ticket)["state"], "reserved")
        client.manage("cancel", ticket=ticket)

    def test_traversal_and_safe_fields(self):
        run = self.start()
        with self.connect(run) as (call, client):
            call("read", error="reader_no_focus")
            first = call("first")
            self.assertEqual(first["focus"]["position"], 1)
            call("previous", error="reader_boundary")
            self.assertEqual(call("next")["focus"]["position"], 2)
            self.assertEqual(call("previous"), first)
            last = call("last")
            self.assertEqual(last["focus"]["position"], first["focus"]["total"])
            call("next", error="reader_boundary")
            self.assertEqual(call("read"), last)
            call("reset")
            self.assertEqual(call("previous"), last)
            secure = call("focus", id="password")
            self.assertTrue(secure["focus"]["secure"])
            self.assertEqual(secure["phrase"], "secure text field")
            self.assertNotIn("password", json.dumps(secure))
            self.rejected(call, client, "reader_unidentified")
            self.assertTrue(call("focus", id="disabled")["focus"]["disabled"])
            self.rejected(call, client, "reader_inactive")
            call("focus", id="covered", error="reader_hidden")
            call("focus", id="missing", error="reader_not_found")
            self.rejected(call, client, "reader_no_focus")
            call("announcements", error="unsupported")

    def test_delivery_and_effect_are_independent(self):
        run = self.start()
        with self.connect(run) as (call, client):
            self.assertEqual(call("focus", id="count")["focus"]["label"], "0")
            for identifier, expected in (("inert", "0"), ("increment", "1")):
                chosen = call("focus", id=identifier)
                self.assertEqual(chosen["focus"]["role"], "button")
                self.assertTrue(chosen["focus"]["unique_id"])
                ticket = client.reserve()
                self.assertTrue(call("activate", ticket=ticket)["dispatched"])
                self.assertEqual(call("activate", ticket=ticket), {"prior": True})
                self.assertEqual(call("focus", id="count")["focus"]["label"], expected)
                self.assertEqual(node(run.call("tree"), "count")["label"], expected)

    def test_independent_journal_cursors_and_observer_limits(self):
        run = self.start("announcements", capture_announcements=True)
        with self.connect(run) as (call, client):
            self.assertEqual(call("announcements")["entries"], [])
            call("focus", id="burst")
            self.assertTrue(call("activate", ticket=client.reserve())["dispatched"])
            self.assertEqual(call("focus", id="state")["focus"]["label"], "burst")
            page = call("announcements")
            self.assertTrue(page["partial"])
            self.assertEqual([item["text"] for item in page["entries"]],
                             ["First pulse", "First pulse", "Last pulse"])
            self.assertEqual([item["id"] for item in page["entries"]], [1, 2, 3])
            call("reset")
            self.assertEqual(call("announcements")["entries"], [])
        with self.connect(run) as (other, _):
            self.assertEqual(other("announcements")["entries"], page["entries"])
        with self.connect(run, "observer") as (observer, client):
            self.assertEqual(observer("focus", id="burst")["focus"]["role"], "button")
            self.rejected(observer, client, "denied")
            observer("announcements", error="denied")

    def test_journal_preserves_loss_counts_and_continues_after_each_page(self):
        run = self.start("announcements", capture_announcements=True)
        with self.connect(run) as (call, client):
            call("focus", id="flood")
            self.assertTrue(call("activate", ticket=client.reserve())["dispatched"])
            pages = [call("announcements") for _ in range(4)]
            self.assertEqual([p["next"] for p in pages], [24, 40, 56, 72])
            self.assertEqual([p["more"] for p in pages], [True, True, True, False])
            for page in pages:
                self.assertEqual((page["oldest"], page["overwritten"], page["expired"]), (9, 8, 0))
            self.assertEqual([entry["id"] for p in pages for entry in p["entries"]], list(range(9, 73)))
            self.assertEqual(call("announcements")["entries"], [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
