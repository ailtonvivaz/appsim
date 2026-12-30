"""Local state isolation with synthetic values and disposable sentinels."""
import errno
import json
import os
import shutil
import sqlite3
import tempfile
from contextlib import closing
import unittest
from unittest.mock import patch

from lifecycle import CLI, Client, EngineCase, EngineError, node, until


class Storage(EngineCase):
    def stop(self, run):
        run.disconnect()
        run.manage("stop")
        status = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        self.assertEqual(status["cleanup"], "complete")
        return run

    def clone(self, run, name, **opts):
        args = dict(name=name, include_data=True, **opts)
        copy = self.track(run.manage("clone", args=args, ticket=self.client.reserve()))
        self.assertEqual(copy.manage("status")["reason"], "cloned")
        return copy

    def start(self, run, mode="normal"):
        args = self.inspect(mode)
        args.pop("name")
        reply = run.manage("relaunch", ticket=self.client.reserve(), args=args)
        self.assertEqual(reply["instance"], run.target["instance"])
        self.assertNotEqual(reply["generation"], run.target["generation"])
        self.runs.remove(run)
        return self.track(reply).ready()

    def path(self, run):
        return self.root / "instances" / run.target["instance"]

    def stored(self, run):
        return node(run.call("tree"), "stored")["label"]

    def save(self, run, count):
        for _ in range(count):
            self.assertTrue(run.tap("increment")["dispatched"])
        self.assertTrue(run.tap("save")["dispatched"])
        self.assertEqual(self.stored(run), f"preferences {count} key {count}")

    def test_clone_and_relaunch(self):
        source = self.launch().ready()
        peer = self.launch().ready()
        self.save(source, 1)
        self.assertEqual(self.stored(peer), "preferences 0 key empty")
        with self.assertRaisesRegex(EngineError, "busy"):
            self.clone(source, "live")
        observer = Client(CLI, source.manage("grant",args={"role":"observer"})["auth"])
        self.stop(source)
        with self.assertRaisesRegex(EngineError, "denied"):
            source.manage("clone", args={"name":"no-consent"}, ticket=self.client.reserve())
        marker = "home/Documents/test-marker"
        permission = "state/permissions.json"
        (self.path(source) / marker).write_text("source")
        (self.path(source) / permission).write_text(json.dumps({"camera":"denied"}))
        default = self.clone(source,"default")
        included = self.clone(source,"explicit",include_keychain=True,include_permissions=True)
        self.assertFalse((self.path(default) / permission).exists())
        self.assertFalse((self.path(default) / "state/keychain.plist").exists())
        self.assertEqual((self.path(included) / permission).read_bytes(), (self.path(source) / permission).read_bytes())
        (self.path(included) / marker).write_text("destination")
        self.assertEqual((self.path(source) / marker).read_text(), "source")
        # The untouched peer stays live through five other launches. Renew
        # its lease explicitly before each group, including on a busy host.
        peer.manage("renew", ticket=self.client.reserve())
        old = source
        source = self.start(source)
        self.assertEqual(old.manage("previous")["stage"],"exited")
        for cmd in ["stop","status","renew","dispose"]:
            with self.assertRaisesRegex(EngineError, "stale_generation"):
                old.manage(cmd)
        with self.assertRaisesRegex(EngineError, "denied"):
            observer.manage("status", source.target)
        default = self.start(default)
        included = self.start(included)
        self.assertEqual(self.stored(default), "preferences 1 key empty")
        self.assertEqual(self.stored(included), "preferences 1 key 1")
        self.assertEqual(self.stored(source), "preferences 1 key 1")
        self.save(included, 2)
        self.save(source, 3)
        peer.manage("renew", ticket=self.client.reserve())
        source = self.start(self.stop(source))
        included = self.start(self.stop(included))
        self.assertEqual(self.stored(source), "preferences 3 key 3")
        self.assertEqual(self.stored(included), "preferences 2 key 2")
        self.assertEqual(self.stored(peer), "preferences 0 key empty")

    def test_clone_rebinds_only_the_prepared_application_support_directory(self):
        origin = self.stop(self.launch().ready())

        def domain(run):
            return "org.appsim.fixture.counter.appsim-" + run.target["instance"]

        def support(run):
            return self.path(run) / "home/Library/Application Support"

        folder = support(origin) / domain(origin) / "Store" / "nested"
        other = support(origin) / (domain(origin) + ".old")
        documents = self.path(origin) / "home/Documents" / domain(origin)
        for index, parent in enumerate((folder, other, documents)):
            parent.mkdir(parents=True, exist_ok=True)
            (parent / "record").write_bytes(bytes([index]) + domain(origin).encode())

        first = self.clone(origin, "first")
        second = self.clone(first, "second")
        for run in (first, second):
            record = support(run) / domain(run) / "Store/nested/record"
            self.assertEqual(record.read_bytes(), bytes([0]) + domain(origin).encode())
            self.assertFalse((support(run) / domain(origin)).exists())
            self.assertEqual((support(run) / other.name / "record").read_bytes(), (other / "record").read_bytes())
            old = self.path(run) / "home/Documents" / domain(origin) / "record"
            self.assertEqual(old.read_bytes(), (documents / "record").read_bytes())
        self.assertFalse((support(second) / domain(first)).exists())
        (support(first) / domain(first) / "Store/nested/record").write_bytes(b"changed")
        self.assertEqual((folder / "record").read_bytes(),
                         (support(second) / domain(second) / "Store/nested/record").read_bytes())

    def test_clone_rejects_a_file_in_place_of_the_prepared_support_directory(self):
        origin = self.stop(self.launch().ready())
        domain = "org.appsim.fixture.counter.appsim-" + origin.target["instance"]
        entry = self.path(origin) / "home/Library/Application Support" / domain
        entry.parent.mkdir(parents=True, exist_ok=True)
        entry.write_bytes(b"keep this file")
        with self.assertRaisesRegex(EngineError, "unsafe_storage"):
            self.clone(origin, "conflict")
        self.assertEqual(entry.read_bytes(), b"keep this file")
        self.assertEqual(len(self.client.manage("list")), 1)

    def test_host_sentinels_and_descendants(self):
        self.assertEqual(self.client.manage("list"), [])
        sentinel = self.root / "test-sentinel"
        sentinel.write_text("unchanged")
        sibling = self.root / "instances/test-sibling"
        (sibling / "home").mkdir(mode=0o700, parents=True)
        second = sibling / "home/sentinel"
        second.write_text("unchanged")
        try:
            run = self.launch("probe").ready()
            self.assertIn(self.stored(run), [f"files denied child {code}" for code in (errno.EACCES, errno.EPERM)])
            self.assertEqual(node(run.call("tree"),"count")["label"],"0")
            self.stop(run)
            (self.path(run) / "state/permissions.json").write_text(json.dumps({"camera":"granted"}))
            run = self.start(run,"probe")
            self.assertEqual(node(run.call("tree"),"count")["label"],"3")
            self.assertIn(self.stored(run), [f"files denied child {code}" for code in (errno.EACCES, errno.EPERM)])
            self.assertEqual(sentinel.read_text(), "unchanged")
            self.assertEqual(second.read_text(), "unchanged")
        finally:
            shutil.rmtree(sibling)

    def test_name_conflict_does_not_leave_destination_locks(self):
        source = self.stop(self.launch().ready())
        name = source.manage("status")["name"]
        locks = self.root / "locks"
        original = set(locks.iterdir())
        for _ in range(3):
            with self.assertRaisesRegex(EngineError, "conflict"):
                self.clone(source, name)
        self.assertEqual(set(locks.iterdir()), original)
        self.assertEqual(len(self.client.manage("list")), 1)

    def test_replaced_data_directory_blocks_disposal(self):
        run = self.stop(self.launch().ready())
        base = self.path(run)
        disposer = Client(CLI, run.manage("grant", args={"role": "dispose"})["auth"])
        for name in ("home", "state"):
            original = self.root / ("saved-" + name)
            data = base / name
            data.rename(original)
            data.mkdir(mode=0o700)
            marker = data / "unowned"
            marker.write_text("unchanged")
            try:
                with self.assertRaisesRegex(EngineError, "unsafe_storage"):
                    disposer.manage("dispose", run.target, ticket=disposer.reserve())
                self.assertEqual(marker.read_text(), "unchanged")
                self.assertEqual(run.manage("status")["storage"], "retained")
            finally:
                if base.exists():
                    marker.unlink()
                    data.rmdir()
                    original.rename(data)

    def test_retention_and_expired_tickets(self):
        args = self.inspect()
        ticket = self.client.reserve()
        run = self.track(self.client.manage("launch",args=args,ticket=ticket)).ready()
        run.cleanup()
        self.runs.remove(run)
        self.assertTrue(list((self.root / "locks").iterdir()))
        unused = self.client.reserve()
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            with db:
                db.execute("UPDATE operations SET expires=0 WHERE id=?",(unused,))
                db.execute("UPDATE operations SET finished_at=1 WHERE finished_at IS NOT NULL")
                db.execute("UPDATE instances SET disposed_at=1 WHERE disposed_at IS NOT NULL")
        with self.assertRaisesRegex(EngineError,"expired"):
            self.client.manage("operation",ticket=unused)
        self.client.reserve()
        for value in (unused,ticket):
            with self.assertRaisesRegex(EngineError,"expired"):
                self.client.manage("launch",args=args,ticket=value)
        self.assertEqual(self.client.manage("list"),[])
        self.assertEqual(list((self.root / "locks").iterdir()),[])
        replacement = self.track(self.client.manage("launch",args=args,ticket=self.client.reserve())).ready()
        self.assertNotEqual(replacement.target["instance"], run.target["instance"])
        self.assertEqual(self.stored(replacement),"preferences 0 key empty")

    def test_history_and_redaction(self):
        default = self.launch().ready()
        self.assertFalse(default.manage("history")["enabled"])
        self.assertEqual(default.manage("history")["events"], [])
        args = dict(self.inspect(),history=True)
        run = self.track(self.client.manage("launch",args=args,ticket=self.client.reserve())).ready()
        self.assertNotIn("fixture-password",json.dumps(run.call("tree")))
        run.tap("increment")
        values = run.manage("history")
        self.assertTrue(values["enabled"])
        self.assertIn("running", [v["stage"] for v in values["events"]])
        for entry in values["events"]:
            self.assertEqual(set(entry), {"time_ms","stage","health","cleanup","revision"})
        observer = Client(CLI,run.manage("grant",args={"role":"observer"})["auth"])
        with self.assertRaisesRegex(EngineError, "denied"):
            observer.manage("history",run.target)
        self.assertEqual(run.manage("clear_history",ticket=self.client.reserve())["events"],[])
        self.assertEqual(run.manage("history")["events"],[])
        self.stop(run)
        self.assertEqual(run.manage("history")["events"][-1]["stage"],"exited")
        run.cleanup()
        self.assertEqual(run.manage("history")["events"],[])
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
            records = "\n".join(db.iterdump())
            for secret in ("fixture-password",self.client.auth,observer.auth,args["path"],str(self.root)):
                self.assertNotIn(secret,records)

    def test_exception_and_environment_are_absent_from_recovery_evidence(self):
        markers = ["fixture-password", "fixture-error-canary", "SyntheticFixtureError",
                   "fixture-env-canary", "fixture-input-canary", "fixture-path-canary",
                   self.client.auth, str(self.root)]
        args = dict(self.inspect("redaction"), history=True)
        with tempfile.TemporaryDirectory(prefix="fixture-path-canary-", dir=self.root.parent) as tmp:
            args["path"] = shutil.copytree(args["path"], os.path.join(tmp, "Counter.app"))
            with patch.dict(os.environ, {"COUNTER_TEST_PRIVATE":"fixture-env-canary"}):
                launch = self.client.reserve()
                run = self.track(self.client.manage("launch", args=args, ticket=launch)).ready()
                tree = run.call("tree")
                self.assertEqual(node(tree,"stored")["label"], "clean")
                invalid = self.client.reserve()
                with self.assertRaisesRegex(EngineError, "^invalid_request$"):
                    run.call("touch", {"x":1, "y":1, "revision":tree["geometry"]["revision"],
                                       "extra":"fixture-input-canary"}, invalid)
                self.assertEqual(self.client.manage("cancel",ticket=invalid)["state"], "canceled")
                tap = self.client.reserve()
                with self.assertRaisesRegex(EngineError, "^outcome_unknown$"):
                    run.tap("increment", tap)
            self.stop(run)
            operation = self.client.manage("operation", ticket=tap)
            self.assertEqual(operation["state"], "unknown")
            status = run.manage("status")
            self.assertIsNotNone(status["confirmed_ms"])
            self.assertEqual(status["last_stage"],"running")
            self.assertIn("tree",status["fidelity"])
            self.assertGreaterEqual(status["confirmed_ms"],status["interactive_ms"])
            messages = json.dumps([tree, operation, status, run.manage("history"),
                                   self.client.manage("operation",ticket=launch)])
            with closing(sqlite3.connect(self.root / "registry.sqlite")) as db:
                rows = "\n".join(db.iterdump())
            for secret in markers:
                self.assertNotIn(secret, messages)
                self.assertNotIn(secret, rows)

    def test_refuse_unsafe_clone_and_disposal(self):
        source = self.stop(self.launch().ready())
        sentinel = self.root / "outside"
        sentinel.write_bytes(b"outside")
        path = self.path(source)
        payload = path / "home/Documents/unsafe"
        for link in (os.symlink, os.link, lambda _, p: os.mkfifo(p)):
            link(sentinel, payload)
            try:
                with self.assertRaisesRegex(EngineError, "unsafe_storage"):
                    self.clone(source, "unsafe")
            finally:
                payload.unlink()
            self.assertEqual(len(self.client.manage("list")), 1)
            self.assertEqual(sentinel.read_bytes(), b"outside")
        original = path.with_name("moved")
        path.rename(original)
        path.mkdir(mode=0o700)
        other = path / "outside"
        other.write_bytes(b"unowned")
        try:
            disposer = Client(CLI, source.manage("grant",args={"role":"dispose"})["auth"])
            with self.assertRaisesRegex(EngineError, "unsafe_storage"):
                disposer.manage("dispose", source.target, ticket=disposer.reserve())
            self.assertEqual(other.read_bytes(), b"unowned")
        finally:
            other.unlink()
            path.rmdir()
            original.rename(path)
        payload.symlink_to(sentinel)
        source.cleanup()
        self.assertEqual(sentinel.read_bytes(), b"outside")


if __name__ == "__main__":
    unittest.main(verbosity=2)
