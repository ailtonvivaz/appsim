"""Independent test observer for the Rust SDK process-loss schedule."""
import json
import os
from pathlib import Path
import re
import signal
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lifecycle import CLI, Observer, image, until


def main():
    directory, instance, generation, point, step = sys.argv[1:]
    role = {
        "copying": "supervisor",
        "signing": "parent",
        "pre-publication": "supervisor",
        "pre-release": "supervisor",
        "released": "supervisor",
        "stopping": "supervisor",
    }[point]
    if not all(re.fullmatch("[a-f0-9]{32}", token) for token in (instance, generation)):
        raise ValueError("invalid test target")
    root = Path(directory).resolve(strict=True)
    watcher = Observer(root, dict(instance=instance, generation=generation))
    hit = json.loads((root / ("hit-" + point)).read_bytes())
    record = watcher.record()
    if (record["generation"] != generation or record["instance"] != instance or
            record[role]["pid"] != hit["pid"] or record["bundle"] != "org.appsim.fixture.counter"):
        raise RuntimeError("test target changed")
    if point in ("copying", "signing"):
        base = root / "instances" / instance
        if record["child"] is not None or os.path.lexists(base / "app.app"):
            raise RuntimeError("unexpected app publication during preparation")
        if step != "check-exit":
            signing = point == "signing"
            if (record["stage"] != "preparing" or (hit["child"] is not None) != signing or
                    (base / "input").is_dir() != signing or
                    (base / "prepared.app" / record["executable"]).is_file() != signing):
                raise RuntimeError("wrong preparation boundary")
    if step == "check-exit":
        until(watcher.gone)
    elif step == "interrupt" or (step == "check-copy" and point == "copying"):
        if not (root / ("wait-" + point)).is_file() or image(hit["pid"]) != CLI:
            raise RuntimeError("expected a paused test engine")
        if step == "check-copy":
            return
        watcher.signal(role, signal.SIGKILL)
        until(lambda: image(hit["pid"]) is None)
        if point in ("copying", "stopping"):
            until(lambda: image(record["parent"]["pid"]) is None)
        else:
            until(lambda: image(hit["child"]) is None)
    else:
        raise ValueError("invalid observer step")


if __name__ == "__main__":
    main()
