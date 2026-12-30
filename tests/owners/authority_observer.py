"""Coordinate a disposable SDK test with phase names only on the pipes."""
from contextlib import closing
import os
from pathlib import Path
import re
import select
import sqlite3
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lifecycle import CLI, Observer, image, until
from management_capacity import partial_management


def phase(name):
    print(name, flush=True)
    if not select.select([sys.stdin], [], [], 20)[0] or sys.stdin.readline() != "next\n":
        raise RuntimeError(f"lost test coordinator at {name}")


def fixture(root, instance, generation):
    if not all(re.fullmatch("[a-f0-9]{32}", value) for value in (instance, generation)):
        raise ValueError("invalid fixture target")
    watcher = Observer(root, dict(instance=instance, generation=generation))
    record = watcher.record()
    if (record["instance"] != instance or record["generation"] != generation or
            record["bundle"] != "org.appsim.fixture.counter" or record["stage"] != "running"):
        raise RuntimeError("expected a running counter fixture")
    return watcher, record


def active(root, record):
    app = root / "instances" / record["instance"] / "app.app" / record["executable"]
    for role, expected in (("child", app), ("supervisor", CLI), ("parent", CLI)):
        if image(record[role]["pid"]) != expected:
            raise RuntimeError(f"original fixture {role} unavailable")


def unavailable(root, record, kind):
    # No substitute listener. A regular file must remain untouched.
    endpoint = root / f"{record['generation']}.{kind}.sock"
    if endpoint.is_symlink() or not endpoint.is_socket():
        raise RuntimeError("unexpected fixture endpoint")
    with tempfile.TemporaryDirectory(dir=root) as directory:
        saved = Path(directory) / "original"
        marker = Path(directory) / "marker"
        marker.write_bytes(b"offline")
        original = marker.lstat()
        endpoint.rename(saved)
        try:
            marker.rename(endpoint)
            phase(f"{kind}-offline")
            if not os.path.samestat(original, endpoint.lstat()) or endpoint.read_bytes() != b"offline":
                raise RuntimeError("temporary sentinel changed")
        finally:
            saved.replace(endpoint)


def retired(watcher):
    until(lambda: watcher.gone() and watcher.record()["storage"] == "disposed", timeout=12)


def main(directory, instance, generation, other, other_generation):
    root = Path(directory).resolve(strict=True)
    subject, record = fixture(root, instance, generation)
    sibling, control = fixture(root, other, other_generation)
    if instance == other or generation == other_generation:
        raise ValueError("expected independent fixture generations")
    active(root, record)
    active(root, control)
    unavailable(root, record, "live")
    phase("live-restored")

    with closing(sqlite3.connect(root / "registry.sqlite")) as db:
        db.execute("BEGIN EXCLUSIVE")
        try:
            unavailable(root, record, "manage")
            active(root, record)
            with partial_management(root, record) as (pending, _):
                phase("exclusive-reader")
                active(root, record)
                active(root, control)
                if select.select(pending, [], [], 0)[0]:
                    raise RuntimeError("management readers expired before the owner request")
                phase("exclusive-owner")
                until(lambda: image(record["child"]["pid"]) is None, timeout=5.5)
            active(root, control)
            if not db.in_transaction:
                raise RuntimeError("registry writer released before exit")
        finally:
            db.rollback()
    phase("unlocked")
    retired(subject)
    active(root, control)
    phase("subject-gone")
    retired(sibling)
    if any((root / "instances").iterdir()) or any((root / "trash").iterdir()):
        raise RuntimeError("fixture storage remains after disposal")
    phase("finished")


if __name__ == "__main__":
    main(*sys.argv[1:])
