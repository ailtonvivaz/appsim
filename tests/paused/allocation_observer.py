#!/usr/bin/python3 -I
"""Observe disposable allocation failures. The SDK sees phase names only."""
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
from types import SimpleNamespace

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from substitution_observer import active, fixture, intact, phase, storage
from faults import Faults
from lifecycle import CLI, Run, image, until
from storage_admission import StorageAdmission
from storage_publication import StoragePublication

POINTS = ("allocation-created", "allocation-recorded")
SOURCE = b"retained-fixture-data"


def target(root, instance, generation):
    if root.name != "private-state" or not all(
            re.fullmatch("[a-f0-9]{32}", value) for value in (instance, generation)):
        raise ValueError("invalid allocation target")
    run = Run(None, dict(instance=instance, generation=generation), root)
    record = run.observer.record()
    if (record["instance"] != instance or record["generation"] != generation or
            record["bundle"] != "org.appsim.fixture.counter" or record["offline"] is not True):
        raise RuntimeError("expected an offline counter fixture")
    return run, record


def source_marker(root, source):
    run, record = target(root, **source)
    if record["stage"] != "exited" or record["storage"] != "retained":
        raise RuntimeError("clone source is not retained")
    until(run.observer.gone)
    documents = storage(root, record) / "home" / "Documents"
    if not stat.S_ISDIR(documents.lstat().st_mode):
        raise RuntimeError("unexpected documents directory")
    return documents / "allocation-source"


def interrupt_clone(root):
    plan = root / "allocation-plan"
    schedule = json.loads(plan.read_bytes())
    point, source = schedule["point"], schedule["source"]
    if point not in POINTS:
        raise ValueError("unexpected allocation pause")
    marker = source_marker(root, source)
    with marker.open("xb") as output:
        output.write(SOURCE)
    info = marker.lstat()
    plan.unlink()
    case = Faults()
    case.root = root
    with case.pause(point) as reached:
        # The real request inherits the SDK's stdin. Never parse or copy it.
        with subprocess.Popen([CLI, "request"], stdout=subprocess.PIPE) as child:
            try:
                hit = case.interrupt(child, reached)
            finally:
                if child.poll() is None:
                    child.kill()
            if hit["child"] is not None or child.returncode != -signal.SIGKILL:
                raise RuntimeError("wrong clone interruption boundary")
    # A failed wrapper would also produce EOF. Require independent evidence.
    with (root / "allocation-interrupted").open("x") as output:
        json.dump(dict(source=source, hit=hit, dev=info.st_dev, ino=info.st_ino), output)


def rejected_write(case, run, field):
    injector = StorageAdmission()
    injector.root = case.root
    injector.temp = SimpleNamespace(name=case.root)
    with injector.reject_publication(run, field):
        phase("armed")
        until(lambda: run.observer.record()["supervisor"] is not None)
        supervisor = run.observer.record()["supervisor"]
        until(lambda: image(supervisor["pid"]) is None)
        record = run.observer.record()
        for key in ("parent", "child", "storage_id", "home_id", "state_id"):
            case.assertIsNone(record[key])
        injector.check_storage(record)
        case.assertFalse(os.path.lexists(case.staging(run)))


def require_custody(case, run, record, original, recorded):
    stage = case.staging(run)
    scratch = case.root / ("allocation-proof-" + record["generation"])
    scratch.mkdir(mode=0o700)
    saved, owned = scratch / "saved", scratch / "unidentified"
    if recorded:
        stage.rename(saved)
        for directory in (stage, stage / "home", stage / "state"):
            directory.mkdir(mode=0o700)
    unknown = case.identities(stage)
    markers = {}

    def preserved(directory):
        case.assertEqual(case.identities(directory), unknown)
        for category, info in markers.items():
            intact(directory / category / "marker", info, category.encode())

    try:
        # Identical names and empty children alone cannot establish ownership.
        for name in ("empty", "marked"):
            if name == "marked":
                for category in ("home", "state"):
                    marker = stage / category / "marker"
                    with marker.open("xb") as output:
                        output.write(category.encode())
                    markers[category] = marker.lstat()
            phase(name)
            current = run.observer.record()
            for key in original:
                case.assertEqual(current[key], record[key])
            case.assertFalse(os.path.lexists(case.directory(run)))
            case.assertFalse(os.path.lexists(case.root / "trash" / record["instance"]))
            preserved(stage)
            if not markers:
                case.check_empty(stage)
    finally:
        # Only the fixture owner can take custody of the unidentified tree.
        if case.identities(stage) == unknown:
            stage.rename(owned)
        if recorded and not os.path.lexists(stage):
            case.assertEqual(case.identities(saved), original)
            case.check_empty(saved)
            saved.rename(stage)
    return lambda: preserved(owned)


def observe(directory, instance, generation, other, sibling, fault):
    root = Path(directory).resolve(strict=True)
    run, record = target(root, instance, generation)
    peer, live = fixture(root, other, sibling)
    if instance == other or generation == sibling or live["offline"] is not True:
        raise ValueError("expected a separate offline sibling")
    active(root, live)
    case = StoragePublication()
    case.root = root
    case.sibling = Run(None, peer.target, root)
    base, stage = case.directory(run), case.staging(run)
    trash = root / "trash" / instance
    case.assertFalse(os.path.lexists(base) or os.path.lexists(trash))
    clone = fault.startswith("clone-")
    recorded = fault == "allocation-recorded"
    check_unknown = None
    if fault in ("storage_id", "home_id"):
        rejected_write(case, run, fault)
    else:
        point = fault[len("clone-"):] if clone else fault
        if point not in POINTS:
            raise ValueError("unexpected allocation fault")
        hit = json.loads((root / ("hit-" + point)).read_bytes())
        case.assertIsNone(hit["child"])
        case.assertIsNone(record["parent"])
        case.assertIsNone(record["child"])
        original = case.identities(stage)
        case.check_empty(stage)
        for key, identity in original.items():
            case.assertEqual(record[key], identity if point == "allocation-recorded" else None)
        if clone:
            proof = root / "allocation-interrupted"
            witness = json.loads(proof.read_bytes())
            proof.unlink()
            case.assertEqual(witness["hit"], hit)
            case.assertEqual(record["stage"], "cloning")
            case.assertIsNone(record["supervisor"])
            case.assertNotIn(witness["source"]["instance"], (instance, other))
        else:
            case.assertEqual(record["stage"], "preparing")
            case.assertTrue((root / ("wait-" + point)).is_file())
            case.kill_supervisor(record["supervisor"], hit["pid"])
            phase("interrupted")
        case.assertTrue(run.observer.gone())
        case.assertEqual(case.identities(stage), original)
        check_unknown = require_custody(case, run, record, original, point == "allocation-recorded")

    def check_neighbors():
        active(root, live)
        current = peer.record()
        for key in ("generation", "parent", "child", "supervisor"):
            case.assertEqual(current[key], live[key])
        if clone:
            marker = source_marker(root, witness["source"])
            info = marker.lstat()
            case.assertTrue(stat.S_ISREG(info.st_mode))
            case.assertEqual((info.st_dev, info.st_ino), (witness["dev"], witness["ino"]))
            case.assertEqual(marker.read_bytes(), SOURCE)
        if check_unknown:
            check_unknown()

    phase("recover")
    case.assertTrue(run.observer.gone())
    case.assertFalse(os.path.lexists(stage) or os.path.lexists(trash))
    for name in ("recovered", "dispose"):
        check_neighbors()
        if recorded:
            case.assertEqual(case.identities(base), original)
        else:
            case.assertFalse(os.path.lexists(base))
        phase(name)
    case.assertEqual(run.observer.record()["storage"], "disposed")
    case.assertFalse(any(os.path.lexists(path) for path in (stage, base, trash)))
    check_neighbors()


if __name__ == "__main__":
    if sys.argv[1:] == ["request"]:
        interrupt_clone(Path(os.environ["APPSIM_RUST_ROOT"]).resolve(strict=True))
    else:
        observe(*sys.argv[1:])
