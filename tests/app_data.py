"""Owner-only inspection of a disposable app home, with synthetic data only."""
import json
import os
import plistlib
import unittest

from lifecycle import CLI, Client, EngineCase, EngineError, node, until


class AppData(EngineCase):
    def start(self, previous=None, enabled=True):
        args = dict(self.inspect("app-data"), offline=True)
        if enabled:
            args["inspect_data"] = True
        if previous is None:
            target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        else:
            del args["name"]
            target = previous.manage("relaunch", args=args, ticket=self.client.reserve())
            self.runs.remove(previous)
        run = self.track(target).ready()
        self.assertEqual(node(run.call("tree"), "state")["label"], "Ready")
        return run

    def stop(self, run):
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)

    def home(self, run):
        return self.root / "instances" / run.target["instance"] / "home"

    def inspect_file(self, run, path):
        value = run.manage("data_content", args={"source": path})
        self.assertEqual(value["source"], path)
        self.assertNotIn("canary", json.dumps(value))
        return value

    def test_live_preferences_text_and_committed_rows(self):
        run = self.start()
        listing = run.manage("data_sources")
        sources = {entry["source"]: entry["kind"] for entry in listing["sources"]}
        self.assertEqual(list(sources), sorted(sources))
        self.assertNotIn(str(self.root), json.dumps(listing))
        self.assertEqual(sources["Documents/note.txt"], "text")
        self.assertEqual(self.inspect_file(run, "Documents/note.txt")["text"], "hello café\n")
        card = self.inspect_file(run, "Documents/card.json")
        self.assertEqual(card["kind"], "json")
        self.assertEqual(json.loads(card["text"]), {
            "label": "Example", "items": [1, 2], "account": {"access_token": "[redacted]"}
        })
        prefs = "Library/Preferences/org.appsim.fixture.appdata.appsim-" + run.target["instance"] + ".plist"
        self.assertEqual(sources[prefs], "plist")
        defaults = json.loads(self.inspect_file(run, prefs)["text"])
        self.assertEqual(defaults["score"], 42)
        self.assertEqual(defaults["password"], "[redacted]")

        source = next(s for s in sources if s.endswith("/items.sqlite"))
        self.assertTrue(source.startswith("Library/Application Support/"))
        self.assertEqual(sources[source], "sqlite")
        self.assertFalse(any(s.endswith(("-shm", "-wal", "-journal")) for s in sources))
        wal = (self.home(run) / (source + "-wal")).read_bytes()
        self.assertTrue(wal)
        self.assertEqual(self.inspect_file(run, source)["tables"], ["items", 'quoted "table'])

        def page(table="items", **options):
            return run.manage("data_table", args=dict(source=source, table=table, **options))

        first = page(limit=2)
        self.assertEqual(first["columns"], ["id", "name", "payload", "api_key"])
        self.assertEqual(first["rows"], [[1, "red", {"bytes": 3}, "[redacted]"],
                                          [2, "green", None, "[redacted]"]])
        self.assertTrue(first["more"])
        last = page(offset=2, limit=2)
        self.assertEqual(last["offset"], 2)
        self.assertEqual(last["rows"], [[3, "blue", None, "[redacted]"]])
        self.assertFalse(last["more"])
        self.assertEqual(page('quoted "table')["rows"], [])
        for name in ("names", "credentials", "sqlite_schema", 'items"; DROP TABLE items; --'):
            with self.assertRaisesRegex(EngineError, "^not_found$"):
                page(name)
        for arg in ({"sql": "SELECT 1"}, {"limit": 0}, {"limit": 51}, {"offset": -1},
                    {"offset": 100001}, {"offset": 1.5}, {"limit": True}, {"limit": None}):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                page(**arg)
        self.assertEqual(len(page()["rows"]), 3)
        self.assertEqual(wal, (self.home(run) / (source + "-wal")).read_bytes())
        self.assertFalse(list(self.root.glob(".inspect-*")))

    def test_only_owner_and_only_authorized_generation(self):
        run = self.start()
        self.assertTrue(run.manage("status")["inspect_data"])
        for role in ("observer", "driver", "dispose"):
            grant = run.manage("grant", args={"role": role})
            peer = Client(CLI, grant["auth"])
            for command, args in (("data_sources", {}),
                                  ("data_content", {"source": "Documents/note.txt"}),
                                  ("data_table", {"source": "Documents/file.db", "table": "items"})):
                with self.assertRaisesRegex(EngineError, "^denied$"):
                    peer.manage(command, run.target, args=args)
        self.stop(run)
        self.assertTrue(run.manage("data_sources")["sources"])
        newer = self.start(previous=run, enabled=False)
        with self.assertRaisesRegex(EngineError, "^stale_generation$"):
            run.manage("data_sources")
        with self.assertRaisesRegex(EngineError, "^unsupported$"):
            newer.manage("data_sources")

    def test_traversal_links_private_names_and_read_limits(self):
        run = self.start()
        self.stop(run)
        for path in ("../state/secret.sqlite", "Documents/../../state/secret.sqlite",
                     "/tmp/file.txt", "Documents/.hidden.txt", "Library/Caches/file.db"):
            with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.inspect_file(run, path)

        home = self.home(run)
        docs = home / "Documents"
        outside = self.root / "sentinel"
        outside.write_text("outside-canary")
        for link in (os.symlink, os.link, lambda _, path: os.mkfifo(path)):
            path = docs / "entry.txt"
            link(outside, path)
            try:
                with self.assertRaisesRegex(EngineError, "^unsafe_storage$"):
                    self.inspect_file(run, "Documents/entry.txt")
                self.assertNotIn("entry.txt", json.dumps(run.manage("data_sources")))
            finally:
                path.unlink()
        (docs / "nested").symlink_to(self.root)
        try:
            with self.assertRaisesRegex(EngineError, "^unsafe_storage$"):
                self.inspect_file(run, "Documents/nested/sentinel.txt")
        finally:
            (docs / "nested").unlink()
        (docs / "test.db").write_bytes(b"")
        (docs / "test.db-wal").symlink_to(outside)
        try:
            with self.assertRaisesRegex(EngineError, "^unsafe_storage$"):
                self.inspect_file(run, "Documents/test.db")
        finally:
            (docs / "test.db-wal").unlink()

        (docs / "private-key.json").write_text('{"value":"file-canary"}')
        (docs / "large.txt").write_bytes(b"a" * (128 * 1024 + 1))
        (docs / "bad.json").write_bytes(b"{")
        prefs = home / "Library/Preferences/other.plist"
        prefs.write_bytes(plistlib.dumps({"marker": "domain-canary"}))
        (docs / "public.plist").write_bytes(plistlib.dumps({"ok": True, "payload": b"abc"}))
        for path, error in (("Documents/private-key.json", "unsupported"),
                            ("Documents/large.txt", "oversize"), ("Documents/bad.json", "unsupported"),
                            ("Library/Preferences/other.plist", "unsupported")):
            with self.assertRaisesRegex(EngineError, f"^{error}$"):
                self.inspect_file(run, path)
        preview = self.inspect_file(run, "Documents/public.plist")
        self.assertEqual(json.loads(preview["text"]), {"ok": True, "payload": {"bytes": 3}})
        for number in range(130):
            (docs / f"{number}.txt").touch()
        listing = run.manage("data_sources")
        self.assertTrue(listing["partial"])
        self.assertEqual(len(listing["sources"]), 128)
        self.assertEqual(outside.read_text(), "outside-canary")


if __name__ == "__main__":
    unittest.main()
