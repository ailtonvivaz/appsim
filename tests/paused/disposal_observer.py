#!/usr/bin/python3 -I
"""Watch a disposable fixture. Only interrupt a matching direct request child."""
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from faults import Faults
from lifecycle import CLI, Observer, until


def watcher(root, instance, generation):
    if not all(re.fullmatch("[0-9a-f]{32}", token) for token in (instance, generation)):
        raise ValueError("invalid disposal target")
    subject = Observer(root, dict(instance=instance, generation=generation))
    record = subject.record()
    if (record["instance"] != instance or record["generation"] != generation or
            record["bundle"] != "org.appsim.fixture.counter" or record["stage"] != "exited"):
        raise RuntimeError("unexpected fixture or generation")
    until(subject.gone, timeout=3)
    return subject


def check_storage(subject, point):
    record = subject.record()
    expected = "disposed" if point == "verify" else "disposing"
    if record["storage"] != expected or record["cleanup"] != "complete":
        raise RuntimeError("wrong disposal state")
    for directory, present in (("instances", point == "disposing"),
                               ("trash", point in ("trashed", "removing"))):
        path = subject.root / directory / record["instance"]
        if os.path.lexists(path) != present:
            raise RuntimeError(f"unexpected {directory} entry during {point}")
        if present:
            info = path.lstat()
            if (not stat.S_ISDIR(info.st_mode) or
                    record["storage_id"] != dict(dev=info.st_dev, ino=info.st_ino)):
                raise RuntimeError("fixture storage identity changed")


def request(root):
    plan = root / "disposal-pause"
    if not plan.is_file():
        # Grant issuance, reservations and receipt queries pass through unchanged.
        os.execv(CLI, [str(CLI), "request"])
    schedule = json.loads(plan.read_bytes())
    plan.unlink()
    point = schedule["point"]
    if point not in ("disposing", "trashed", "removing", "removed"):
        raise ValueError("invalid disposal pause")
    subject = watcher(root, **schedule["target"])
    case = Faults()
    case.root = root
    with case.pause(point) as reached:
        # Inherit the SDK's stdin without inspecting credentials or request data.
        with subprocess.Popen([CLI, "request"], stdout=subprocess.PIPE) as child:
            try:
                hit = reached()
                if hit["pid"] != child.pid or hit["child"] is not None:
                    raise RuntimeError("wrong request child")
                check_storage(subject, point)
                (root / "hit-disposal-observer").touch(exist_ok=False)
                until(lambda: not (root / "wait-disposal-observer").exists(), timeout=5)
                # Recheck the image and direct child immediately before delivery.
                case.interrupt(child, reached)
            finally:
                if child.poll() is None:
                    child.kill()
            if child.returncode != -signal.SIGKILL:
                raise RuntimeError("request was not interrupted")
    (root / "disposal-interrupted").touch(exist_ok=False)


if __name__ == "__main__":
    directory = Path(os.environ["APPSIM_RUST_ROOT"]).resolve(strict=True)
    if sys.argv[1:] == ["request"]:
        request(directory)
    elif sys.argv[1] == "verify":
        check_storage(watcher(directory, *sys.argv[2:]), "verify")
    else:
        raise ValueError("unexpected observer operation")
