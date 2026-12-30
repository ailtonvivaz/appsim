"""Deterministic interruptions. Requires a debug engine with --features test-hooks."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
import ctypes
import json
import os
from pathlib import Path
import signal
import shutil
import sqlite3
import tempfile
import time
import unittest

from lifecycle import CLI, LIB, EngineCase, EngineError, center, count_fds, exchange, image, node, until


class Faults(EngineCase):
    @contextmanager
    def pause(self, name):
        wait = self.root / ("wait-" + name)
        hit = self.root / ("hit-" + name)
        hit.unlink(missing_ok=True)
        wait.touch(exist_ok=False)

        def reached():
            until(hit.is_file, timeout=6)
            point = json.loads(hit.read_bytes())
            self.assertEqual(image(point["pid"]), CLI)
            return point

        try:
            yield reached
        finally:
            wait.unlink(missing_ok=True)

    def submit(self, client, cmd, ticket, args=None, target=None):
        proc = client.process("request")
        request = dict(v=1, id="lost", cmd=cmd, auth=client.auth, ticket=ticket,
                       args=args or {}, **(target or {}))
        proc.stdin.write(json.dumps(request).encode() + b"\n")
        proc.stdin.close()
        return proc

    def interrupt(self, proc, reached):
        point = reached()
        self.assertEqual(point["pid"], proc.pid)
        proc.kill()
        proc.wait(timeout=3)
        self.assertEqual(proc.stdout.read(), b"")
        proc.stdout.close()
        return point

    def test_interrupted_admission_rolls_back(self):
        args = self.inspect()
        ticket = self.client.reserve()
        with self.pause("before-commit") as reached:
            with self.submit(self.client, "launch", ticket, args) as proc:
                self.interrupt(proc, reached)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "reserved")
        self.assertEqual(self.client.manage("list"), [])
        self.assertFalse(list((self.root / "instances").iterdir()))
        self.assertFalse(list(self.root.glob("*.sock")))
        self.assertEqual(self.client.manage("cancel", ticket=ticket)["state"], "canceled")

    def test_admission_without_starter(self):
        args = self.inspect()
        ticket = self.client.reserve()
        with self.pause("admitted") as reached:
            with self.submit(self.client, "launch", ticket, args) as proc:
                self.interrupt(proc, reached)
        run = self.track(self.client.manage("operation", ticket=ticket))
        status = run.manage("reconcile")
        self.assertEqual(status["stage"], "exited")
        self.assertIsNone(run.observer.record()["child"])
        self.assertEqual(self.client.manage("launch", args=args, ticket=ticket)["generation"],
                         run.target["generation"])

    def test_lost_launch_reply(self):
        args = self.inspect()
        ticket = self.client.reserve()
        with self.pause("launch-reply") as reached:
            with self.submit(self.client, "launch", ticket, args) as proc:
                hit = self.interrupt(proc, reached)
        run = self.track(self.client.manage("operation", ticket=ticket)).ready()
        self.assertEqual(run.observer.record()["supervisor"]["pid"], hit["child"])
        child = run.observer.record()["child"]
        repeated = self.client.manage("launch", args=args, ticket=ticket)
        self.assertEqual(repeated["generation"], run.target["generation"])
        self.assertEqual(run.observer.record()["child"], child)
        self.assertEqual(len(self.client.manage("list")), 1)

    def test_corrupted_nested_signature_prevents_publication(self):
        with tempfile.TemporaryDirectory(dir=self.root.parent) as directory:
            args = self.inspect()
            source = Path(directory) / "Counter.app"
            shutil.copytree(args["path"], source)
            helper = Path("Helpers") / "Counter"
            (source / helper).parent.mkdir()
            shutil.copy2(source / "Counter", source / helper)
            args["path"] = str(source)
            inspect = lambda: self.client.manage("inspect", args={"path": str(source)})
            args["build"] = inspect()["build"]
            with self.pause("before-verify") as reached:
                ticket = self.client.reserve()
                run = self.track(self.client.manage("launch", args=args, ticket=ticket))
                hit = reached()
                self.assertEqual(hit["pid"], run.observer.record()["parent"]["pid"])
                base = self.root / "instances" / run.target["instance"]
                with (base / "prepared.app" / helper).open("r+b") as binary:
                    binary.seek(16384)
                    byte = binary.read(1)[0]
                    binary.seek(16384)
                    binary.write(bytes([byte ^ 1]))
            state = self.client.wait(run.target, lambda s: s["stage"] == "exited")
            self.assertEqual(state["reason"], "signing_failed")
            self.assertEqual(state["last_stage"], "preparing")
            self.assertIsNone(run.observer.record()["child"])
            self.assertFalse((base / "app.app").exists())
            self.assertEqual(inspect()["build"], args["build"])

    def test_slow_signing_keeps_renewal_and_preparation_alive(self):
        with self.pause("signing") as reached:
            run = self.launch()
            hit = reached()
            self.assertEqual(hit["pid"], run.observer.record()["parent"]["pid"])
            first = run.manage("status")
            self.assertEqual(first["stage"], "preparing")
            # Cross the heartbeat silence limit while the tool is still held.
            time.sleep(5.25)
            fresh = run.manage("renew", ticket=self.client.reserve())
            self.assertGreater(fresh["expires_ms"], first["expires_ms"])
            self.assertEqual(run.manage("status")["stage"], "preparing")
            self.assertIsNone(run.observer.record()["child"])
        run.ready()
        self.assertEqual(node(run.call("tree"), "count")["label"], "0")

    def assert_unpublished(self, run, hit):
        until(lambda: image(hit["child"]) is None, timeout=3)
        self.assertIsNone(run.observer.record()["child"])
        self.assertFalse((self.root / "instances" / run.target["instance"] / "app.app").exists())

    def test_stop_during_signing(self):
        with self.pause("signing") as reached:
            run = self.launch()
            hit = reached()
            self.assertTrue(run.manage("stop")["accepted"])
            state = self.client.wait(run.target, lambda s: s["stage"] == "exited", limit=4)
            self.assertEqual(state["reason"], "requested")
            self.assertEqual(state["cleanup"], "complete")
            self.assert_unpublished(run, hit)

    def test_supervisor_loss_during_signing(self):
        with self.pause("signing") as reached:
            run = self.launch()
            hit = reached()
            self.assertEqual(hit["pid"], run.observer.record()["parent"]["pid"])
            run.observer.signal("supervisor", signal.SIGKILL)
            until(lambda: image(hit["pid"]) is None, timeout=4)
            until(lambda: image(run.observer.record()["supervisor"]["pid"]) is None, timeout=4)
            state = run.manage("reconcile")
            self.assertEqual(state["stage"], "exited")
            self.assertEqual(state["cleanup"], "complete")
            self.assert_unpublished(run, hit)

    def test_signing_timeout_is_distinct_from_invalid_signature(self):
        with self.pause("signing") as reached:
            args = dict(self.inspect(), offline=True, diagnostics=True)
            run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve()))
            hit = reached()
            # Keep the test gate closed through the entire per-tool deadline.
            until(lambda: run.manage("status")["stage"] == "exited", timeout=15)
            state = run.manage("status")
            self.assertEqual(state["reason"], "signing_timeout")
            self.assertEqual(state["last_stage"], "preparing")
            self.assertEqual(state["cleanup"], "complete")
            self.assert_unpublished(run, hit)
            report = run.manage("diagnostic_report")
            self.assertEqual(report["reason"], "signing_timeout")
            self.assertEqual(report["assessment"], "launch_failure")

    def test_death_during_start(self):
        sibling = self.launch().ready()
        for point in ["signing", "pre-publication", "pre-release", "released"]:
            with self.subTest(point=point):
                with self.pause(point) as reached:
                    run = self.launch()
                    hit = reached()
                    role = "parent" if point == "signing" else "supervisor"
                    self.assertEqual(hit["pid"], run.observer.record()[role]["pid"])
                    run.observer.signal(role, signal.SIGKILL)
                until(lambda: image(hit["child"]) is None)

                def recovered():
                    try:
                        return run.manage("reconcile")["stage"] == "exited"
                    except EngineError as e:
                        self.assertIn(str(e), ("busy", "cleanup_blocked"))
                        return False

                until(recovered)
                until(run.observer.gone)
                self.assertEqual(node(sibling.call("tree"), "count")["label"], "0")

    def test_first_health_report_survives_a_competing_writer(self):
        sibling = self.launch().ready()
        self.assertTrue(sibling.tap("increment")["dispatched"])
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as writer:
            with self.pause("first-probe") as probe:
                with self.pause("released") as released:
                    run = self.launch()
                    child = released()["child"]
                    # The exact child and release gate have already been
                    # published. Block only the subsequent health reports.
                    writer.execute("BEGIN IMMEDIATE")
                try:
                    self.assertEqual(probe()["child"], child)
                    # Hold the writer past the full SQLite contention budget.
                    time.sleep(.65)
                    self.assertIsNotNone(image(child))
                finally:
                    writer.rollback()
                # No subsequent probe or renewal can mask a lost report.
                until(lambda: run.manage("status")["health"] == "channel_ready", timeout=2)
                self.assertIsNone(run.manage("status")["interactive_ms"])
            run.ready()
            status = run.manage("status")
            self.assertIsNotNone(status["channel_ms"])
            self.assertGreaterEqual(status["interactive_ms"], status["channel_ms"])
            self.assertEqual(run.observer.record()["child"]["pid"], child)
            self.assertEqual(node(run.call("tree"), "count")["label"], "0")
            self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")

    def test_delayed_first_reply_keeps_channel_synchronized(self):
        with self.pause("first-probe") as reached:
            run = self.launch()
            hit = reached()
            self.assertEqual(hit["child"],run.observer.record()["child"]["pid"])
            run.observer.signal("child",signal.SIGSTOP)
        try:
            time.sleep(1.65)
        finally:
            run.observer.signal("child",signal.SIGCONT)
        run.ready()
        self.assertEqual(node(run.call("tree"),"count")["label"],"0")

    def test_slow_copy_allows_renewal(self):
        with self.pause("copying") as reached:
            run = self.launch()
            reached()
            first = run.manage("status")
            self.assertEqual(first["stage"], "preparing")
            time.sleep(5.25)
            fresh = run.manage("renew", ticket=self.client.reserve())
            self.assertGreater(fresh["expires_ms"], first["expires_ms"])
        run.ready()

    def test_stop_before_release(self):
        with self.pause("pre-release") as reached:
            run = self.launch()
            child = reached()["child"]
            self.assertEqual(image(child).name, "launcher")
            self.assertTrue(run.manage("stop")["accepted"])
        until(lambda: image(child) is None)
        final = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        self.assertEqual(final["reason"], "requested")

    def test_supervisor_lost_during_stop_racing_recovery(self):
        sibling = self.launch().ready()
        run = self.launch().ready()
        with self.pause("stopping") as reached:
            self.assertTrue(run.manage("stop")["accepted"])
            reached()
            run.observer.signal("supervisor", signal.SIGKILL)
        until(lambda: image(run.observer.record()["parent"]["pid"]) is None)
        until(lambda: image(run.observer.record()["supervisor"]["pid"]) is None)
        with ThreadPoolExecutor(max_workers=2) as pool:
            replies = list(pool.map(run.manage, ["reconcile"] * 2))
        self.assertTrue(any(reply["stage"] == "exited" for reply in replies))
        self.assertEqual(run.manage("reconcile")["cleanup"], "complete")
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "0")
        until(run.observer.gone)

    def test_parent_lost_before_reporting_suspended_child(self):
        sibling = self.launch().ready()
        with self.pause("before-child-report") as reached:
            run = self.launch()
            point = reached()
            child = point["child"]
            path = self.root / "instances" / run.target["instance"] / "bin/launcher"
            self.assertEqual(image(child), path)
            self.assertIsNone(run.observer.record()["child"])
            os.kill(child, signal.SIGSTOP)
            try:
                run.observer.signal("parent", signal.SIGKILL)
                until(lambda: image(child) is None, timeout=5)
                result = self.client.wait(run.target, lambda s: s["stage"] == "exited")
                self.assertEqual(result["recovery"], "unpublished_launcher")
                self.assertEqual(result["reason"], "parent_lost")
                self.assertEqual(result["cleanup"], "complete")
            finally:
                if image(child) == path:
                    os.kill(child, signal.SIGCONT)
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "0")

    def test_both_owners_die_before_publication(self):
        with self.pause("pre-publication") as reached:
            run = self.launch()
            child = reached()["child"]
            path = self.root / "instances" / run.target["instance"] / "bin/launcher"
            self.assertEqual(image(child), path)
            os.kill(child, signal.SIGSTOP)
            try:
                run.observer.signal("parent", signal.SIGKILL)
                run.observer.signal("supervisor", signal.SIGKILL)
                until(lambda: image(run.observer.record()["supervisor"]["pid"]) is None)
                until(lambda: image(run.observer.record()["parent"]["pid"]) is None)
                # Only the run's process group and this generation's private
                # interlock can provide evidence about a pre-release child.
                group = run.observer.record()["supervisor"]["pid"]
                self.assertEqual(os.getpgid(child), group)
                gate = self.root / "locks" / (run.target["generation"] + ".gate")
                holders = (ctypes.c_int * 4)()
                size = LIB.proc_listpidspath(2, group, os.fsencode(gate), 0, holders, ctypes.sizeof(holders))
                self.assertEqual(size, ctypes.sizeof(ctypes.c_int))
                self.assertEqual(holders[0], child)
                # A new file at the same path is neither a free gate nor
                # evidence for targeting the suspended launcher.
                original = self.root / "original-gate"
                gate.rename(original)
                gate.touch(mode=0o600)
                try:
                    with self.assertRaisesRegex(EngineError, "cleanup_blocked"):
                        run.manage("reconcile")
                    self.assertEqual(run.manage("status")["cleanup"], "blocked")
                    self.assertEqual(image(child), path)
                finally:
                    original.replace(gate)
                result = run.manage("reconcile")
                self.assertEqual(result["cleanup"], "complete")
                self.assertEqual(result["recovery"], "unpublished_launcher")
                self.assertIsNone(result["exit"])
                self.assertEqual(run.observer.record()["child"]["pid"], child)
                until(lambda: image(child) is None)
            finally:
                if image(child) == path:
                    os.kill(child, signal.SIGCONT)
            until(lambda: image(child) is None)
        self.assertEqual(run.manage("reconcile")["stage"], "exited")

    def test_expired_queued_input_never_runs(self):
        run = self.launch().ready()
        tree = run.call("tree")
        x, y = center(node(tree, "increment"))
        args = dict(x=x, y=y, revision=tree["geometry"]["revision"])
        ticket = self.client.reserve()
        with ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("queued") as reached:
                future = pool.submit(exchange, run.proc, 2, self.client.auth, "touch",
                                     run.target, args, ticket, 250)
                reached()
                time.sleep(.3)
            with self.assertRaisesRegex(EngineError, "deadline"):
                future.result(timeout=4)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "rejected")
        self.assertEqual(node(run.call("tree"), "count")["label"], "0")

    def test_full_input_queue_preserves_management_and_drops_expired_jobs(self):
        run = self.launch().ready()
        tree = run.call("tree")
        point = center(node(tree, "increment"))
        args = dict(x=point[0], y=point[1], revision=tree["geometry"]["revision"])
        tickets = [self.client.reserve() for _ in range(36)]
        supervisor = run.observer.record()["supervisor"]["pid"]
        before = count_fds(supervisor)

        def tap(bridge, ticket):
            try:
                exchange(bridge, 2, self.client.auth, "touch", run.target, args, ticket, 100)
            except EngineError as error:
                return str(error)
            raise AssertionError("expired input reached the app")

        with ExitStack() as stack, ThreadPoolExecutor(max_workers=8) as pool:
            peers = [stack.enter_context(self.client.process("control")) for _ in range(7)]
            for peer in peers:
                exchange(peer, 2, self.client.auth, "hello", run.target)
            with self.pause("queued") as reached:
                first = pool.submit(tap, run.proc, tickets[0])
                reached()
                replies = []
                for i in range(1, len(tickets), len(peers)):
                    replies.extend(pool.map(tap, peers, tickets[i:i+len(peers)]))
                self.assertEqual(first.result(timeout=2), "outcome_unknown")
                self.assertEqual(replies.count("busy"), 3)
                self.assertEqual(replies.count("outcome_unknown"), 32)
                self.assertEqual(run.manage("status")["stage"], "running")
                run.manage("renew", ticket=self.client.reserve())
            # The pause is gone, but the worker may still be retiring all 32
            # entries. Wait on the management plane before reading the UI.
            until(lambda: all(self.client.manage("operation", ticket=t)["state"] == "rejected"
                              for t in tickets), timeout=5)
            self.assertEqual(node(run.call("tree"), "count")["label"], "0")
        for ticket in tickets:
            op = self.client.manage("operation", ticket=ticket)
            self.assertEqual(op["state"], "rejected")
            self.assertIn(op["result"]["error"], ("busy", "deadline"))
        until(lambda: count_fds(supervisor) <= before, timeout=3)

    def test_writer_contention_after_dispatch_never_replays(self):
        run = self.launch().ready()
        with closing(sqlite3.connect(self.root / "registry.sqlite")) as writer, \
                ThreadPoolExecutor(max_workers=1) as pool:
            for held, after in [(False, "1"), (True, "2")]:
                ticket = self.client.reserve()
                with self.pause("after-ui") as reached:
                    result = pool.submit(run.tap, "increment", ticket)
                    reached()
                    writer.execute("BEGIN IMMEDIATE")
                try:
                    if held:
                        with self.assertRaisesRegex(EngineError, "outcome_unknown"):
                            result.result(timeout=2)
                    else:
                        time.sleep(.08)
                        self.assertFalse(result.done())
                finally:
                    writer.rollback()
                if not held:
                    self.assertTrue(result.result(timeout=2)["dispatched"])
                else:
                    # Expiry applies to unused reservations. A dispatched
                    # action must remain recoverable across maintenance.
                    with writer:
                        writer.execute("UPDATE operations SET expires=0 WHERE id=?", (ticket,))
                    self.client.reserve()
                state = "dispatching" if held else "complete"
                self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], state)
                self.assertEqual(run.tap("increment", ticket)["state"], state)
                self.assertEqual(node(run.call("tree"), "count")["label"], after)
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "unknown")

    def test_cancel_race(self):
        sibling = self.launch("swift-uikit").ready()
        for point, count in [("queued", "0"), ("dispatching", "1"), ("after-ui", "1")]:
            with self.subTest(point=point), ThreadPoolExecutor(max_workers=1) as pool:
                run = self.launch("swift-uikit").ready()
                ticket = self.client.reserve()
                with self.pause(point) as reached:
                    future = pool.submit(run.tap, "increment", ticket)
                    reached()
                    result = self.client.manage("cancel", ticket=ticket)
                    self.assertEqual(result["state"], "canceled" if point == "queued" else "dispatching")
                    self.assertEqual(node(sibling.call("tree"), "count")["label"], "0")
                if point == "queued":
                    with self.assertRaisesRegex(EngineError, "canceled"):
                        future.result(timeout=6)
                else:
                    self.assertTrue(future.result(timeout=6)["dispatched"])
                    self.assertEqual(run.tap("increment", ticket)["state"],"complete")
                self.assertEqual(node(run.call("tree"), "count")["label"], count)
                run.cleanup()
                self.runs.remove(run)
                sibling.manage("renew",ticket=self.client.reserve())

    def test_recovery_wins_before_clone_locks(self):
        run = self.launch().ready()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        ticket = self.client.reserve()
        with ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("clone-admitted") as reached:
                job = pool.submit(run.manage, "clone", args={"name":"copy", "include_data":True},
                                  ticket=ticket)
                reached()
                destination = self.track(self.client.manage("operation", ticket=ticket))
                self.assertEqual(destination.manage("reconcile")["storage"], "disposed")
            with self.assertRaisesRegex(EngineError, "canceled"):
                job.result(timeout=6)
        path = self.root / "instances" / destination.target["instance"]
        self.assertFalse(path.exists())
        self.assertEqual(run.manage("status")["storage"], "retained")
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "rejected")

    def test_clone_cannot_write_through_a_replaced_ancestor(self):
        run = self.launch().ready()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        instances = self.root / "instances"
        marker = instances / run.target["instance"] / "home/Documents/marker"
        marker.write_text("private")
        outside = self.root / "outside"
        outside.mkdir(mode=0o700)
        ticket = self.client.reserve()
        with ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("cloning") as reached:
                job = pool.submit(run.manage, "clone", args={"name":"copy", "include_data":True},
                                  ticket=ticket)
                reached()
                destination = self.track(self.client.manage("operation", ticket=ticket))
                docs = instances / destination.target["instance"] / "home/Documents"
                original = self.root / "original-documents"
                docs.rename(original)
                docs.symlink_to(outside)
            try:
                with self.assertRaisesRegex(EngineError, "cleanup_blocked"):
                    job.result(timeout=6)
                with self.assertRaisesRegex(EngineError, "cleanup_blocked"):
                    destination.manage("reconcile")
                self.assertTrue(docs.is_symlink())
                self.assertEqual(destination.manage("status")["cleanup"], "blocked")
            finally:
                if docs.is_symlink():
                    docs.unlink()
                original.rename(docs)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertEqual(marker.read_text(), "private")
        self.assertEqual(destination.manage("reconcile")["storage"], "disposed")
        self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "rejected")

    def test_interrupted_clone_excludes_launch_and_delete(self):
        source = self.launch().ready()
        source.tap("save")
        source.disconnect()
        source.manage("stop")
        self.client.wait(source.target, lambda s: s["stage"] == "exited")
        until(source.observer.gone)
        args = self.inspect()
        del args["name"]
        ticket = self.client.reserve()
        with self.pause("cloning") as reached:
            with self.submit(self.client, "clone", ticket,
                             {"name":"half","include_data":True},source.target) as proc:
                reached()
                destination = self.track(self.client.manage("operation",ticket=ticket))
                for run in [source,destination]:
                    with self.assertRaisesRegex(EngineError,"busy"):
                        run.manage("relaunch",args=args,ticket=self.client.reserve())
                    disposer = type(self.client)(CLI, run.manage("grant",args={"role":"dispose"})["auth"])
                    with self.assertRaisesRegex(EngineError,"busy"):
                        disposer.manage("dispose",run.target,ticket=disposer.reserve())
                self.interrupt(proc,reached)
        self.assertEqual(destination.manage("reconcile")["storage"], "disposed")
        self.assertEqual(self.client.manage("operation",ticket=ticket)["state"], "rejected")
        self.assertEqual(source.manage("status")["storage"], "retained")
        self.assertEqual(len(self.client.manage("list")),1)

    def test_swap_after_disposal_intent(self):
        run = self.launch().ready()
        run.manage("stop")
        self.client.wait(run.target,lambda s: s["stage"]=="exited")
        until(run.observer.gone)
        disposer = type(self.client)(CLI,run.manage("grant",args={"role":"dispose"})["auth"])
        base = self.root / "instances" / run.target["instance"]
        original = base.with_name("original")
        sentinel = base / "outside"
        with ThreadPoolExecutor(max_workers=1) as pool:
            with self.pause("disposing") as reached:
                job = pool.submit(disposer.manage,"dispose",run.target,ticket=disposer.reserve())
                reached()
                base.rename(original)
                base.mkdir(mode=0o700)
                sentinel.write_text("unowned")
            try:
                with self.assertRaisesRegex(EngineError,"unsafe_storage"):
                    job.result(timeout=5)
                self.assertEqual(sentinel.read_text(),"unowned")
            finally:
                sentinel.unlink()
                base.rmdir()
                original.rename(base)
        self.assertEqual(run.manage("reconcile")["storage"],"disposed")

    def test_disposal_canceled_or_interrupted_before_durable_intent(self):
        run = self.launch().ready()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        base = self.root / "instances" / run.target["instance"]
        marker = base / "home/Documents/marker"
        marker.write_bytes(b"kept")
        disposer = type(self.client)(CLI, run.manage("grant", args={"role":"dispose"})["auth"])
        for cancel in (True, False):
            with self.subTest(cancel=cancel):
                ticket = disposer.reserve()
                with ExitStack() as clients:
                    with self.pause("disposal-queued") as reached:
                        proc = clients.enter_context(self.submit(disposer, "dispose", ticket, target=run.target))
                        self.assertEqual(reached()["pid"], proc.pid)
                        self.assertEqual(disposer.manage("operation", ticket=ticket)["state"], "queued")
                        self.assertTrue(run.manage("reconcile")["held"])
                        if cancel:
                            self.assertEqual(disposer.manage("cancel", ticket=ticket)["state"], "canceled")
                        else:
                            self.interrupt(proc, reached)
                    if cancel:
                        self.assertEqual(proc.wait(timeout=5), 3)
                        self.assertEqual(json.loads(proc.stdout.read())["error"], "canceled")
                self.assertEqual(run.manage("reconcile")["storage"], "retained")
                self.assertEqual(disposer.manage("operation", ticket=ticket)["state"], "canceled")
                prior = disposer.manage("dispose", run.target, ticket=ticket)
                self.assertEqual(prior["state"], "canceled")
                self.assertEqual(marker.read_bytes(), b"kept")

    def test_interrupted_disposal(self):
        sibling = self.launch().ready()
        for point in ("disposing", "trashed", "removing", "removed"):
            with self.subTest(point=point):
                run = self.launch().ready()
                run.manage("stop")
                self.client.wait(run.target, lambda s: s["stage"] == "exited")
                until(run.observer.gone)
                disposer = type(self.client)(CLI, run.manage("grant", args={"role":"dispose"})["auth"])
                ticket = disposer.reserve()
                with self.pause(point) as reached:
                    with self.submit(disposer, "dispose", ticket, target=run.target) as proc:
                        self.interrupt(proc, reached)
                for _ in range(2):
                    self.assertEqual(run.manage("reconcile")["storage"], "disposed")
                self.assertEqual(disposer.manage("operation", ticket=ticket)["state"], "complete")
                self.assertEqual(node(sibling.call("tree"), "count")["label"], "0")


if __name__ == "__main__":
    unittest.main(verbosity=2)
