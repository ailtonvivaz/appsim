"""Darwin native handoff faults. Requires the debug engine with test-hooks.

Observe the original processes before invoking recovery. All signals use a
kernel audit token for the verified process, including resuming a paused child.
"""
from contextlib import ExitStack, closing
import ctypes as c
import json
import os
from pathlib import Path
import select
import signal
import sqlite3
import subprocess
import tempfile
import time
import unittest

import faults
from lifecycle import CLI, Client, EngineCase, Run, image, node, until


SYSTEM = c.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
SELF = c.c_uint32.in_dll(SYSTEM, "mach_task_self_").value
PROC_PIDTBSDINFO, SSTOP, SZOMB, TASK_AUDIT_TOKEN = 3, 4, 5, 15
NOTE_EXITSTATUS = 0x04000000  # Darwin sys/event.h, not exported by every Python.
SPONTANEOUS_SECONDS = 5
SILENCE_SECONDS = 5
STOP_SECONDS = 3 + 2  # Grace, then confirmation.
LAUNCH_BUDGET_MS = 120_000


class ProcessInfo(c.Structure):
    # Darwin struct proc_bsdinfo (sys/proc_info.h).
    _fields_ = [
        ("flags", c.c_uint32), ("state", c.c_uint32), ("xstatus", c.c_uint32),
        ("pid", c.c_uint32), ("ppid", c.c_uint32), ("uid", c.c_uint32),
        ("other_ids", c.c_uint32 * 6), ("names", c.c_char * 48),
        ("nfiles", c.c_uint32), ("group", c.c_uint32), ("other", c.c_uint32 * 4),
        ("seconds", c.c_uint64), ("micros", c.c_uint64),
    ]


def boot_id():
    buf = c.create_string_buffer(64)
    size = c.c_size_t(len(buf))
    if SYSTEM.sysctlbyname(b"kern.bootsessionuuid", buf, c.byref(size), None, c.c_size_t(0)):
        raise RuntimeError("cannot establish the current boot")
    return buf.value.decode("ascii")


def token_for(pid):
    port = c.c_uint32()
    if SYSTEM.task_name_for_pid(SELF, pid, c.byref(port)):
        raise RuntimeError("cannot acquire process identity")
    try:
        token = (c.c_uint32 * 8)()
        count = c.c_uint32(len(token))
        if (SYSTEM.task_info(port, TASK_AUDIT_TOKEN, token, c.byref(count))
                or count.value != len(token)):
            raise RuntimeError("cannot acquire audit token")
    finally:
        SYSTEM.mach_port_deallocate(SELF, port)
    return token


def verify_image(token, expected):
    path = c.create_string_buffer(4096)
    n = SYSTEM.proc_pidpath_audittoken(token, path, len(path))
    if n <= 0 or n >= len(path) or Path(os.fsdecode(path.raw[:n])) != expected:
        raise RuntimeError("audit token does not identify the expected executable")


class HandoffObserver:
    def __init__(self, run, hit):
        self.run = run
        record = run.observer.record()
        self.identities = {key: record[key] for key in ("supervisor", "parent", "child")}
        self.roles = {identity["pid"]: role for role, identity in self.identities.items()}
        self.boot = boot_id()
        base = run.observer.root / "instances" / run.target["instance"]
        self.launcher = base / "bin/launcher"
        self.app = base / "app.app" / "Counter"
        self.paused = {}
        self.exits = {}
        self.exit_evidence = "NOTE_EXIT"
        self.execs = []
        self.forked = False
        if (len(self.roles) != 3 or min(self.roles) <= 1 or
                hit["pid"] != self.pid("supervisor") or hit["child"] != self.pid("child")):
            raise RuntimeError("wrong handoff target")
        self.check("supervisor")
        if (self.check("parent").ppid != self.pid("supervisor") or
                self.check("child").ppid != self.pid("parent")):
            raise RuntimeError("unexpected process tree")
        self.queue = select.kqueue()
        try:
            changes = []
            for pid, role in self.roles.items():
                flags = select.KQ_NOTE_EXIT
                if role == "child":
                    flags |= select.KQ_NOTE_EXEC | select.KQ_NOTE_FORK | NOTE_EXITSTATUS
                changes.append(select.kevent(pid, filter=select.KQ_FILTER_PROC,
                                             flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                             fflags=flags))
            self.queue.control(changes, 0, 0)
        except BaseException:
            self.queue.close()
            raise

    def pid(self, role):
        return self.identities[role]["pid"]

    def kernel_info(self, role):
        identity = self.identities[role]
        pid = identity["pid"]
        current = self.run.observer.record()
        if (current["instance"] != self.run.target["instance"] or
                current["generation"] != self.run.target["generation"] or
                current["bundle"] != "org.appsim.fixture.counter" or not current["offline"] or
                current["executable"] != "Counter" or current[role] != identity or
                current["boot"] != self.boot or identity["boot"] != self.boot):
            raise RuntimeError("fixture identity changed")
        info = ProcessInfo()
        size = SYSTEM.proc_pidinfo(pid, PROC_PIDTBSDINFO, c.c_uint64(0),
                                   c.byref(info), c.sizeof(info))
        if size != c.sizeof(info):
            return None
        if (not info.seconds or info.pid != pid or info.uid != os.geteuid() or
                info.group != self.pid("supervisor") or
                info.seconds * 1_000_000 + info.micros != identity["start_us"]):
            raise RuntimeError("process identity changed")
        return info

    def check(self, role, *, app=False):
        info = self.kernel_info(role)
        expected = (self.app if app else self.launcher) if role == "child" else CLI
        if info is None or info.state == SZOMB or image(self.pid(role)) != expected:
            raise RuntimeError("live process image unavailable or changed")
        return info

    def send(self, role, number):
        info = self.check(role)
        # Only resume or terminate a process we suspended ourselves. Retain
        # the token so cleanup needs no new task port for a stopped process.
        if number == signal.SIGSTOP:
            if role in self.paused or info.state == SSTOP:
                raise RuntimeError("unexpected prior suspension")
            token = token_for(self.pid(role))
        else:
            token = self.paused[role]
        verify_image(token, self.launcher if role == "child" else CLI)
        self.check(role)
        sent = time.monotonic_ns()
        if SYSTEM.proc_signal_with_audittoken(token, number):
            raise OSError(c.get_errno(), "verified test signal failed")
        if number == signal.SIGSTOP:
            self.paused[role] = token
            until(lambda: self.check(role).state == SSTOP, timeout=1)
        else:
            del self.paused[role]
        return sent

    def wait_exit(self, role, deadline, *, parent_stopped=False):
        while role not in self.exits:
            left = (deadline - time.monotonic_ns()) / 1e9
            if left <= 0:
                info = self.kernel_info(role)
                state = info.state if info is not None else "unknown"
                raise AssertionError(f"{role} exit unconfirmed before recovery "
                                     f"(kernel state={state}, exec events={len(self.execs)})")
            events = self.queue.control(None, 6, min(left, .05) if parent_stopped else left)
            observed = time.monotonic_ns()
            for event in events:
                if event.flags & select.KQ_EV_ERROR:
                    raise RuntimeError("independent process observation failed")
                who = self.roles[event.ident]
                if event.fflags & select.KQ_NOTE_EXEC:
                    self.execs.append(observed)
                if event.fflags & select.KQ_NOTE_FORK:
                    self.forked = True
                if event.fflags & select.KQ_NOTE_EXIT:
                    self.exits[who] = observed, event.data
            if parent_stopped and role not in self.exits and not events:
                # A suspended parent cannot wait for its child. A matching
                # zombie is already dead. An absent image alone proves nothing.
                info = self.kernel_info(role)
                if info is not None and info.state == SZOMB and info.ppid == self.pid("parent"):
                    self.exits[role] = time.monotonic_ns(), info.xstatus
                    self.exit_evidence = "SZOMB"
        if self.exits[role][0] > deadline:
            raise AssertionError(f"{role} exit observed after the deadline")

    def lose_owners(self, case, resume_file=None):
        # An awake parent could react to supervisor loss before we kill it.
        # Stop both first. The stalled UI case never pauses the app process.
        self.send("supervisor", signal.SIGSTOP)
        no_control = self.send("parent", signal.SIGSTOP)
        self.send("supervisor", signal.SIGKILL)
        self.wait_exit("supervisor", time.monotonic_ns() + 2_000_000_000)
        self.check("child", app=case in ("stalled", "after-exec"))
        last_kill = self.send("parent", signal.SIGKILL)
        end = last_kill + SPONTANEOUS_SECONDS * 1_000_000_000
        self.wait_exit("parent", end)
        resumed = None
        if resume_file is not None:
            self.check("child", app=case == "after-exec")
            resumed = time.monotonic_ns()
            resume_file.unlink()
        elif case != "stalled":
            if self.check("child").state != SSTOP:
                raise AssertionError("launcher resumed before both owners exited")
            resumed = self.send("child", signal.SIGCONT)
        self.wait_exit("child", end)
        exited, raw_status = self.exits["child"]
        # Events are stamped on receipt. The signal-to-event intervals include
        # scheduling and observer latency. Coalesced exits have no proven order.
        def elapsed(start):
            return round((exited - start) / 1e6, 3)

        return dict(case=case, exit_code=os.waitstatus_to_exitcode(raw_status),
                    exec_events=len(self.execs), forked=self.forked,
                    no_control_upper_ms=elapsed(no_control), last_kill_upper_ms=elapsed(last_kill),
                    after_resume_upper_ms=elapsed(resumed) if resumed is not None else None,
                    observed_after_both_ms=max(0, elapsed(self.exits["parent"][0])))

    def lose_supervisor(self, case, resume_file=None):
        # Keep the parent alive, with its gate descriptor open, but unable
        # to act on either EOF or a missed heartbeat. close() in the outer
        # finally resumes it even if any check or kernel deadline fails.
        buffered = case == "paused-buffered"
        injected = case in ("paused-running", "paused-after-exec")
        self.check("child", app=injected)
        self.send("supervisor", signal.SIGSTOP)
        no_control = self.send("parent", signal.SIGSTOP)
        killed = self.send("supervisor", signal.SIGKILL)
        self.wait_exit("supervisor", killed + 2_000_000_000)
        end = killed + (SILENCE_SECONDS + STOP_SECONDS) * 1_000_000_000
        resumed = None
        if buffered or resume_file is not None:
            # Also hold each side of exec after the release byte has been
            # consumed. A gate read timeout cannot explain either outcome.
            time.sleep(SILENCE_SECONDS + .25)
            if self.check("parent").state != SSTOP:
                raise AssertionError("parent resumed during the silence interval")
            if buffered:
                if self.check("child").state != SSTOP:
                    raise AssertionError("launcher resumed before silence interval ended")
                resumed = self.send("child", signal.SIGCONT)
            else:
                self.check("child", app=injected)
                resumed = time.monotonic_ns()
                resume_file.unlink()
        self.wait_exit("child", end, parent_stopped=True)
        if self.check("parent").state != SSTOP:
            raise AssertionError("parent was not suspended at the child exit observation")
        exited, raw_status = self.exits["child"]
        return dict(case=case, exit_code=os.waitstatus_to_exitcode(raw_status),
                    evidence=self.exit_evidence, parent_stopped=True,
                    exec_events=len(self.execs), forked=self.forked,
                    no_control_upper_ms=round((exited - no_control) / 1e6, 3),
                    last_kill_upper_ms=round((exited - killed) / 1e6, 3),
                    after_resume_upper_ms=round((exited - resumed) / 1e6, 3) if resumed else None)

    def close(self):
        # Resume every still-owned suspension even on an assertion failure.
        with ExitStack() as stack:
            stack.callback(self.queue.close)
            for role in ("child", "supervisor", "parent"):
                if role in self.paused:
                    stack.callback(self.send, role, signal.SIGCONT)


class GuardRecords(unittest.TestCase):
    def check_native(self, filename):
        source = Path(__file__).resolve().with_name(filename)
        with tempfile.TemporaryDirectory(prefix="appsim-guard-") as directory:
            binary = Path(directory) / "check"
            subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-Wall", "-Wextra", "-Werror",
                            source, "-o", binary], check=True, timeout=45)
            subprocess.run([binary], check=True, timeout=6)

    def test_buffered_deadlines_and_independent_clocks(self):
        self.check_native("parent_guard.c")

    def test_launch_options_require_complete_framing(self):
        self.check_native("launch_options.c")


class NativeHandoff(EngineCase):
    pause = faults.Faults.pause
    submit = faults.Faults.submit

    def offline(self, mode):
        args = dict(self.inspect(mode), offline=True)
        return self.track(self.client.manage("launch", args=args, ticket=self.client.reserve()))

    def exercise(self, case):
        phase = case.removeprefix("paused-")
        sibling = self.offline("swift-uikit").ready()
        self.assertTrue(sibling.tap("increment")["dispatched"])
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
        sibling.manage("renew", ticket=self.client.reserve())
        run = observer = None
        try:
            with ExitStack() as stack:
                if case in ("buffered", "paused-buffered"):
                    released = stack.enter_context(self.pause("released"))
                with self.pause("pre-release") as reached:
                    run = self.offline("stall-on-start" if case == "stalled" else "normal")
                    observer = HandoffObserver(run, reached())
                    if phase in ("before-exec", "after-exec"):
                        state = self.root / "instances" / run.target["instance"] / "state"
                        pending = state / ("wait-" + phase)
                        pending.touch(exist_ok=False)
                        stack.callback(pending.unlink, missing_ok=True)
                    elif case not in ("stalled", "paused-running"):
                        observer.send("child", signal.SIGSTOP)
                    if case == "closed":
                        report = observer.lose_owners(case)
                if case in ("buffered", "paused-buffered"):
                    hit = released()
                    self.assertEqual(hit["pid"], observer.pid("supervisor"))
                    self.assertEqual(hit["child"], observer.pid("child"))
                    if case == "paused-buffered":
                        report = observer.lose_supervisor(case)
                    else:
                        report = observer.lose_owners(case)
                if phase in ("before-exec", "after-exec"):
                    until((state / ("hit-" + phase)).is_file, timeout=5)
                    if case != phase:
                        report = observer.lose_supervisor(case, pending)
                    else:
                        report = observer.lose_owners(case, pending)
                if case == "stalled":
                    status = self.client.wait(run.target, lambda s: s["health"] == "stalled")
                    self.assertIsNotNone(status["channel_ms"])
                    self.assertIsNone(status["interactive_ms"])
                    self.assertEqual(status["stage"], "starting")
                    report = observer.lose_owners(case)
                if case == "paused-running":
                    run.ready()
                    report = observer.lose_supervisor(case)
            print(json.dumps(report), flush=True)
            self.assertFalse(report["forked"])
            injected = phase in ("stalled", "after-exec", "running")
            self.assertEqual(report["exec_events"], int(injected))
            self.assertEqual(report["exit_code"], 76 if injected else 74)
        finally:
            # The measurement and all verdicts precede any management recovery.
            try:
                if observer is not None:
                    observer.close()
            finally:
                if run is not None:
                    fresh = Run(Client(CLI, self.client.auth), run.target, self.root)
                    fresh.cleanup()
                    for _ in range(2):
                        final = fresh.manage("reconcile")
                        self.assertEqual(final["stage"], "exited")
                        self.assertEqual(final["cleanup"], "complete")
                        self.assertEqual(final["storage"], "disposed")
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
        self.assertEqual(sibling.manage("status")["health"], "interactive")

    def test_gate_closed_before_permission(self):
        self.exercise("closed")

    def launch_timeout(self, phase):
        native = phase != "before-release"
        injected = phase == "after-exec"

        def now_ms():
            return time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW) // 1_000_000

        def cross_deadline():
            self.assertLess(now_ms(), deadline)
            until(lambda: now_ms() >= deadline, timeout=4)
            observer.check("parent")
            observer.check("child", app=injected)
            self.assertLess(now_ms() - deadline, 1000)
            self.assertGreater(record["expires_ms"], now_ms() + 5000)
            return time.monotonic_ns() + STOP_SECONDS * 1_000_000_000

        def cleanup(target):
            fresh = Run(Client(CLI, self.client.auth), target, self.root)
            fresh.cleanup()
            for _ in range(2):
                final = fresh.manage("reconcile")
                self.assertEqual(final["stage"], "exited")
                self.assertEqual(final["cleanup"], "complete")
                self.assertEqual(final["storage"], "disposed")

        sibling = self.offline("swift-uikit").ready()
        self.assertTrue(sibling.tap("increment")["dispatched"])
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
        sibling.manage("renew", ticket=self.client.reserve())
        args = dict(self.inspect("normal"), offline=True)
        ticket = self.client.reserve()
        with ExitStack() as watch:
            with self.pause("released") as released, ExitStack() as gate:
                with self.pause("pre-release") as pending:
                    # Simulate elapsed preparation in this one private record
                    # before the supervisor reads it. Keep the real lease,
                    # host clocks and sibling untouched.
                    with self.pause("admitted") as admitted:
                        proc = watch.enter_context(self.submit(self.client, "launch", ticket, args))
                        self.assertEqual(admitted()["pid"], proc.pid)
                        run = self.track(self.client.manage("operation", ticket=ticket))
                        watch.callback(cleanup, run.target)
                        record = run.observer.record()
                        self.assertEqual(record["operation"], ticket)
                        self.assertEqual(record["stage"], "reserved")
                        self.assertTrue(record["offline"])
                        self.assertIsNone(record["supervisor"])
                        # Start the silence bound even before supervisor spawn.
                        # A native refusal must beat the earliest possible
                        # heartbeat timeout, including observer latency.
                        start = time.monotonic_ns()
                        deadline = now_ms() + 3000
                        self.assertGreaterEqual(deadline, LAUNCH_BUDGET_MS)
                        record["started_ms"] = deadline - LAUNCH_BUDGET_MS
                        with closing(sqlite3.connect(self.root / "registry.sqlite")) as db, db:
                            changed = db.execute(
                                "UPDATE instances SET record=? WHERE id=? AND generation=? AND revision=0",
                                (json.dumps(record), run.target["instance"], run.target["generation"]))
                            self.assertEqual(changed.rowcount, 1)
                    self.assertEqual(proc.wait(timeout=5), 0)
                    self.assertEqual(json.loads(proc.stdout.read())["ok"], run.target)
                    observer = HandoffObserver(run, pending())
                    watch.callback(observer.close)
                    if native:
                        state = self.root / "instances" / run.target["instance"] / "state"
                        hold = state / ("wait-" + phase)
                        hold.touch(exist_ok=False)
                        gate.callback(hold.unlink, missing_ok=True)
                    else:
                        end = cross_deadline()
                if native:
                    until(lambda: (state / ("hit-" + phase)).is_file()
                          and (self.root / "hit-released").is_file(),
                          timeout=max(0, deadline - now_ms()) / 1000)
                    hit = released()
                    self.assertEqual(hit["pid"], observer.pid("supervisor"))
                    self.assertEqual(hit["child"], observer.pid("child"))
                    end = cross_deadline()
                    hold.unlink()
                    # Keep the supervisor paused until NOTE_EXIT. Neither a
                    # later stop request nor reconciliation can cause the exit.
                    silence = start + SILENCE_SECONDS * 1_000_000_000
                    observer.wait_exit("child", silence - 250_000_000)
                    observer.check("supervisor")
                    self.assertTrue((self.root / "wait-released").is_file())
                else:
                    # Allow a faulty release to reach exec before stop.
                    until(lambda: image(observer.pid("child")) != observer.launcher, timeout=STOP_SECONDS)
                saw_release = (self.root / "hit-released").is_file()
            for role in ("child", "parent", "supervisor"):
                observer.wait_exit(role, end)
            status = run.manage("status")
            report = dict(case="expired-" + phase, exec_events=len(observer.execs),
                          forked=observer.forked, released=saw_release,
                          exit_code=os.waitstatus_to_exitcode(observer.exits["child"][1]),
                          reason=status["reason"])
            if native:
                report["exit_while_paused"] = observer.exit_evidence
                report["before_spawn_to_exit_ms"] = round((observer.exits["child"][0] - start) / 1e6, 3)
            print(json.dumps(report), flush=True)
            self.assertEqual(report["exec_events"], int(injected))
            self.assertFalse(report["forked"])
            self.assertEqual(report["released"], native)
            if native:
                self.assertEqual(report["exit_code"], 76 if injected else 74)
            self.assertEqual(status["reason"], "launch_timeout")
            self.assertEqual(status["started_ms"], record["started_ms"])
            self.assertEqual(status["expires_ms"], record["expires_ms"])
            self.assertLess(status["spawned_ms"], deadline)
            self.assertGreaterEqual(status["stopping_ms"], deadline)
            self.assertLess(status["confirmed_ms"], status["expires_ms"])
            self.assertEqual(status["last_stage"], "starting")
            self.assertIsNone(status["channel_ms"])
            self.assertIsNone(status["interactive_ms"])
            self.assertEqual(status["stage"], "exited")
            self.assertEqual(status["cleanup"], "complete")
            until(run.observer.gone, timeout=STOP_SECONDS)
        self.assertEqual(node(sibling.call("tree"), "count")["label"], "1")
        self.assertEqual(sibling.manage("status")["health"], "interactive")

    def test_launch_timeout_before_release(self):
        self.launch_timeout("before-release")

    def test_launch_timeout_before_exec(self):
        self.launch_timeout("before-exec")

    def test_launch_timeout_after_exec(self):
        self.launch_timeout("after-exec")

    def test_permission_buffered_before_injection(self):
        self.exercise("buffered")

    def test_parent_lost_after_restrictions_before_image_replacement(self):
        self.exercise("before-exec")

    def test_parent_lost_in_new_image_before_watcher(self):
        self.exercise("after-exec")

    def test_injected_guard_with_blocked_main_queue(self):
        self.exercise("stalled")

    def test_suspended_parent_after_restrictions_before_image_replacement(self):
        self.exercise("paused-before-exec")

    def test_suspended_parent_in_new_image_before_watcher(self):
        self.exercise("paused-after-exec")

    def test_supervisor_loss_with_suspended_parent(self):
        self.exercise("paused-running")

    def test_buffered_permission_with_suspended_parent_after_silence(self):
        self.exercise("paused-buffered")


if __name__ == "__main__":
    unittest.main(verbosity=2)
