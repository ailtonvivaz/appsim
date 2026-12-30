#!/usr/bin/python3 -I
"""Interrupt our own request child. The SDK owns the entire request stream."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from faults import Faults
from lifecycle import CLI, Observer, image, until


def interrupt(root):
    point = (root / "request-pause").read_text()
    if point not in ("before-commit", "admitted", "launch-reply"):
        raise ValueError("invalid request pause")
    case = Faults()
    case.root = root
    # Inherit stdin untouched. The existing observer checks the executable
    # and matches the pause PID to this exact subprocess before interrupting.
    with case.pause(point) as reached:
        with subprocess.Popen([CLI, "request"], stdout=subprocess.PIPE) as child:
            try:
                hit = case.interrupt(child, reached)
            finally:
                if child.poll() is None:
                    child.kill()
            if (child.returncode != -signal.SIGKILL or
                    (hit["child"] is not None) != (point == "launch-reply")):
                raise RuntimeError("wrong interruption boundary")
    # An observer failure also closes stdout. Record a confirmed interruption
    # separately so a broken adapter cannot pass as a lost response.
    (root / ("interrupted-" + point)).touch(exist_ok=False)


def observe(root, step, instance, generation):
    watcher = Observer(root, dict(instance=instance, generation=generation))
    record = watcher.record()
    if record["generation"] != generation or record["bundle"] != "org.appsim.fixture.counter":
        raise RuntimeError("wrong fixture generation")
    if step == "never-started":
        if any(record[role] is not None for role in ("supervisor", "parent", "child")):
            raise RuntimeError("unexpected process publication")
        return
    if step == "gone":
        until(watcher.gone)
        return
    hit = json.loads((root / "hit-launch-reply").read_bytes())
    if record["supervisor"]["pid"] != hit["child"] or image(hit["child"]) != CLI:
        raise RuntimeError("launch supervisor changed")
    app = root / "instances" / instance / "app.app" / record["executable"]
    if not record["child"] or image(record["child"]["pid"]) != app:
        raise RuntimeError("original app is not running")
    snapshot = root / "observed-child"
    if step == "remember":
        snapshot.write_text(json.dumps(record["child"]))
    elif step != "compare" or record["child"] != json.loads(snapshot.read_bytes()):
        raise RuntimeError("launch repeated or replaced the original child")


if __name__ == "__main__":
    directory = Path(os.environ["APPSIM_RUST_ROOT"]).resolve(strict=True)
    if sys.argv[1:] == ["request"]:
        interrupt(directory)
    else:
        observe(directory, *sys.argv[1:])
