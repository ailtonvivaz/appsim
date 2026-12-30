"""Suspend one retired debug supervisor across an authorized relaunch.

The observer holds the original audit token and observes the kernel exit.
Neither client receives a process identifier or reads the engine registry.
"""
from contextlib import closing, contextmanager
import ctypes as c
import json
import os
from pathlib import Path
import re
import select
import signal
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from handoff import (PROC_PIDTBSDINFO, SSTOP, SYSTEM, SZOMB, ProcessInfo,
                     boot_id, token_for, verify_image)
from lifecycle import CLI, Observer, image, until


def fixture(root, target):
    if not all(re.fullmatch("[a-f0-9]{32}", target[key]) for key in ("instance", "generation")):
        raise ValueError("invalid test target")
    record = Observer(root, target).record()
    if (record["instance"] != target["instance"] or record["generation"] != target["generation"]
            or record["bundle"] != "org.appsim.fixture.counter" or record["executable"] != "Counter"
            or not record["offline"] or record["boot"] != boot_id()):
        raise RuntimeError("unexpected offline counter generation")
    return record


def resources(root, target):
    record = fixture(root, target)
    base = root / "instances" / target["instance"]
    if record["stage"] != "running" or record["health"] != "interactive":
        raise RuntimeError("live fixture unavailable")
    for role, path in (("parent", CLI), ("supervisor", CLI), ("child", base / "app.app" / "Counter")):
        if image(record[role]["pid"]) != path:
            raise RuntimeError("live process image changed")
    paths = [base, base / "home", base / "state"]
    paths.extend(root / (target["generation"] + suffix) for suffix in (".manage.sock", ".live.sock", ".peer"))
    if any(path.is_symlink() for path in paths):
        raise RuntimeError("fixture storage or endpoint redirected")
    files = [(info.st_dev, info.st_ino) for info in (p.stat() for p in paths)]
    stable = {key: record[key] for key in ("supervisor", "parent", "child", "build", "operation", "endpoints")}
    return stable, files


def state(identity, token):
    """Verify the saved identity independently of the now-replaceable registry row."""
    pid = identity["pid"]
    verify_image(token, CLI)
    info = ProcessInfo()
    size = SYSTEM.proc_pidinfo(pid, PROC_PIDTBSDINFO, c.c_uint64(0), c.byref(info), c.sizeof(info))
    if (size != c.sizeof(info) or info.state == SZOMB or identity["boot"] != boot_id()
            or (info.pid, info.group, info.uid) != (pid, pid, os.geteuid())
            or info.seconds * 1_000_000 + info.micros != identity["start_us"]):
        raise RuntimeError("retired process identity changed")
    return info.state


@contextmanager
def suspended(root, target, sibling):
    root = root.resolve(strict=True)
    old = fixture(root, target)
    control = resources(root, sibling)
    hit = json.loads((root / "hit-retired-owner").read_bytes())
    gate = root / "wait-retired-owner"
    identity = old["supervisor"]
    pid = identity["pid"]
    if (not gate.is_file() or hit != {"pid": pid, "child": None} or pid <= 1
            or target["instance"] == sibling["instance"] or target["generation"] == sibling["generation"]
            or old["stage"] != "exited" or old["cleanup"] != "complete" or old["storage"] != "retained"
            or old["evidence"]["confirmed_ms"] is None or old["reason"] != "requested"
            or any(image(old[role]["pid"]) is not None for role in ("child", "parent"))
            or control[0]["supervisor"] == identity):
        raise RuntimeError("expected a retired supervisor at the debug boundary")
    retained = [(old[key]["dev"], old[key]["ino"]) for key in ("storage_id", "home_id", "state_id")]

    def check_endpoints():
        for prefix in ("", ".pending-"):
            if list(root.glob(prefix + target["generation"] + ".*")):
                raise RuntimeError("retired endpoints remain")

    check_endpoints()
    token = token_for(pid)
    with closing(select.kqueue()) as queue:
        watch = select.kevent(pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                              fflags=select.KQ_NOTE_EXIT | select.KQ_NOTE_EXEC | select.KQ_NOTE_FORK)
        queue.control([watch], 0, 0)
        if state(identity, token) == SSTOP or SYSTEM.proc_signal_with_audittoken(token, signal.SIGSTOP):
            raise RuntimeError("could not suspend the retired supervisor")
        stopped = True

        def resume(generation):
            nonlocal stopped
            if (not stopped or gate.exists() or state(identity, token) != SSTOP
                    or generation in (target["generation"], sibling["generation"])):
                raise RuntimeError("missing handoff while suspended")
            successor = dict(instance=target["instance"], generation=generation)
            live = resources(root, successor)
            if (live[0]["supervisor"] == identity or live[1][:3] != retained
                    or fixture(root, successor)["revision"] <= old["revision"]
                    or resources(root, sibling) != control or queue.control(None, 1, 0)):
                raise RuntimeError("unexpected ownership before resume")
            if SYSTEM.proc_signal_with_audittoken(token, signal.SIGCONT):
                raise RuntimeError("could not resume the retired supervisor")
            stopped = False
            events = queue.control(None, 1, 4)
            if (len(events) != 1 or events[0].ident != pid or events[0].flags & select.KQ_EV_ERROR
                    or not events[0].fflags & select.KQ_NOTE_EXIT
                    or events[0].fflags & (select.KQ_NOTE_EXEC | select.KQ_NOTE_FORK)):
                raise RuntimeError("retired supervisor did not exit cleanly")
            if resources(root, successor) != live or resources(root, sibling) != control:
                raise RuntimeError("resumed supervisor changed a live instance")
            check_endpoints()

        try:
            until(lambda: state(identity, token) == SSTOP, timeout=1)
            yield resume
        finally:
            # A failed assertion or a disconnected SDK coordinator must also
            # release our suspension. Never reacquire a token by PID.
            if stopped and SYSTEM.proc_signal_with_audittoken(token, signal.SIGCONT):
                raise RuntimeError("failed to release the test suspension")


def main(directory, instance, generation, other, other_generation):
    root = Path(directory).resolve(strict=True)
    if root.name != "private-state" or not (root / "wait-retired-observer").is_file():
        raise ValueError("expected the SDK test coordinator")
    with suspended(root, dict(instance=instance, generation=generation),
                   dict(instance=other, generation=other_generation)) as resume:
        (root / "hit-retired-observer").touch(exist_ok=False)
        if not select.select([sys.stdin], [], [], 25)[0]:
            raise RuntimeError("SDK handoff timed out")
        line = sys.stdin.readline(34)
        if not re.fullmatch("[a-f0-9]{32}\n", line):
            raise RuntimeError("SDK handoff interrupted")
        resume(line.rstrip())


if __name__ == "__main__":
    main(*sys.argv[1:])
