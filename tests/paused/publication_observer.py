"""Interrupt one paused offline fixture. Never receive an SDK credential."""
import json
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from observer import CLI, Observer, image, until
from lifecycle import Run
from storage_publication import StoragePublication


def main():
    directory, instance, generation, other, sibling, point, step = sys.argv[1:]
    root = Path(directory).resolve(strict=True)
    if (root.name != "private-state" or instance == other or generation == sibling or
            not all(re.fullmatch("[a-f0-9]{32}", value)
                    for value in (instance, generation, other, sibling)) or
            point not in ("allocation-recorded", "endpoints-recorded", "endpoint-removed")):
        raise ValueError("invalid publication schedule")
    base = root / "instances" / instance
    stage = root / "instances" / (".allocating-" + generation)
    active = [root / (generation + suffix) for suffix in (".manage.sock", ".live.sock", ".peer")]
    pending = [root / (".pending-" + path.name) for path in active]
    present = {path for path in (base, stage, *active, *pending) if os.path.lexists(path)}
    if step in ("recovered", "disposed"):
        # Check physical residue independently of the SDK's terminal report.
        expected = {base} if step == "recovered" else set()
        if present != expected or os.path.lexists(root / "trash" / instance):
            raise RuntimeError("unexpected publication residue")
        return
    expected = {
        "allocation-recorded": {stage},
        "endpoints-recorded": {base, *pending},
        "endpoint-removed": {base, *active[1:]},
    }[point]
    if step != "interrupt" or present != expected or not (root / ("wait-" + point)).is_file():
        raise ValueError("expected a paused test engine")

    # Read identity only to authorize the signal. Recovery assertions never
    # consult the registry or rely on a PID supplied by a client.
    hit = json.loads((root / ("hit-" + point)).read_bytes())
    record = Observer(root, dict(instance=instance, generation=generation)).record()
    if (record["instance"] != instance or record["generation"] != generation or
            record["bundle"] != "org.appsim.fixture.counter" or not record["offline"] or
            record["supervisor"]["pid"] != hit["pid"] or hit["child"] is not None or
            image(hit["pid"]) != CLI):
        raise RuntimeError("wrong fixture supervisor")
    case = StoragePublication()
    case.sibling = Run(None, dict(instance=other, generation=sibling), root)
    case.kill_supervisor(record["supervisor"], hit["pid"])
    pids = [record[role]["pid"] for role in ("parent", "child") if record[role]]
    until(lambda: all(image(pid) is None for pid in pids))


if __name__ == "__main__":
    main()
