#!/usr/bin/python3 -I
"""Observe the offline fixture's exec and exit before losing the launch reply."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import subprocess
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from faults import Faults
from handoff import HandoffObserver
from lifecycle import CLI, Observer, Run, image, until


def inventory(root):
    resources = []
    for pattern in ("instances/*", "trash/*", "*.sock", "*.peer"):
        for path in root.glob(pattern):
            info = path.lstat()
            resources.append([str(path.relative_to(root)), info.st_dev, info.st_ino])
    return sorted(resources)


def watch_launcher(root, hit):
    launcher = image(hit["child"])
    if launcher is None or len(launcher.parents) < 2:
        raise RuntimeError("missing fixture launcher")
    instance = launcher.parents[1].name
    base = root / "instances" / instance
    if not re.fullmatch("[0-9a-f]{32}", instance) or launcher != base / "bin/launcher":
        raise RuntimeError("launcher outside this fixture")
    with (base / "app.app/Info.plist").open("rb") as info:
        if plistlib.load(info).get("FixtureMode") != "exit-on-start":
            raise RuntimeError("unexpected fixture mode")
    record = Observer(root, dict(instance=instance)).record()
    target = dict(instance=instance, generation=record["generation"])
    # HandoffObserver binds all three live images and their relationships to
    # this offline generation before subscribing to the child's kernel events.
    return HandoffObserver(Run(None, target, root), hit)


def interrupt(root):
    case = Faults()
    case.root = root
    if not (root / "wait-stopping").is_file():
        raise RuntimeError("missing retirement barrier")
    baseline = inventory(root)
    with case.pause("launch-reply") as reply, ExitStack() as stack:
        with case.pause("pre-release") as pending:
            # Prove the guard used during recovery actually sees this launcher.
            with case.pause("pre-publication") as created:
                # The real CLI inherits the client's request stream untouched.
                request = stack.enter_context(subprocess.Popen([CLI, "request"], stdout=subprocess.PIPE))
                stack.callback(lambda: request.kill() if request.poll() is None else None)
                launch, first = reply(), created()
                if launch["pid"] != request.pid or launch["child"] != first["pid"]:
                    raise RuntimeError("launch request does not own the supervisor")
            start = pending()
            if start != first:
                raise RuntimeError("launcher changed before release")
            observer = watch_launcher(root, start)
            stack.callback(observer.close)

        # The launcher can exec and exit between any two process snapshots.
        # Its exit code distinguishes fixture code from launcher failure.
        observer.wait_exit("child", time.monotonic_ns() + 5_000_000_000)
        code = os.waitstatus_to_exitcode(observer.exits["child"][1])
        if len(observer.execs) != 1 or observer.forked or code != 23:
            raise RuntimeError("expected one fixture exec and the early fixture exit")
        if case.interrupt(request, reply) != launch or request.returncode != -signal.SIGKILL:
            raise RuntimeError("request was not interrupted at the reply boundary")

    # EOF alone would also occur on an observer error. Require this separate
    # witness to match the receipt recovered by the client.
    with (root / "spawn-witness").open("x") as output:
        json.dump(dict(observer.run.target, starts=len(observer.execs), code=code, baseline=baseline), output)


def verify(root, instance, generation):
    target = dict(instance=instance, generation=generation)
    proof = json.loads((root / "spawn-witness").read_bytes())
    baseline = proof.pop("baseline")
    if proof != dict(target, starts=1, code=23):
        raise RuntimeError("receipt does not identify the observed execution")
    watcher = Observer(root, target)
    if watcher.record()["generation"] != generation:
        raise RuntimeError("generation changed during recovery")
    until(watcher.gone)
    # pathlib glob includes hidden allocation and endpoint staging names.
    if inventory(root) != baseline:
        raise RuntimeError("instance storage or endpoint inventory changed")
    # Every subsequent launcher must cross this barrier before exec, even
    # if it belongs to a new generation or would exit immediately.
    if not (root / "wait-pre-publication").is_file() or (root / "hit-pre-publication").exists():
        raise RuntimeError("unexpected additional launcher or missing guard")


if __name__ == "__main__":
    directory = Path(os.environ["APPSIM_RUST_ROOT"]).resolve(strict=True)
    if sys.argv[1:] == ["request"]:
        interrupt(directory)
    elif len(sys.argv) == 4 and sys.argv[1] == "verify":
        verify(directory, *sys.argv[2:])
    else:
        raise ValueError("invalid observer command")
