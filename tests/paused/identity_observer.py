"""Withhold one offline fixture's child lookup during normal owner shutdown.

Only the observer sees the process identities. It never sends a signal or
issues an engine command. The SDK coordinator exchanges phase names only.
"""
import hashlib
import os
from pathlib import Path
import stat
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lifecycle import image, until
from owners.authority_observer import phase
from paused.retired_observer import fixture, resources


def saved_data(root, target):
    path = root / "instances" / target["instance"] / "state/keychain.plist"
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= 65536:
        raise RuntimeError("expected a small simulated counter store")
    return info.st_dev, info.st_ino, hashlib.sha256(path.read_bytes()).digest()


def exercise(directory, target, sibling, stop, blocked, recover):
    root = Path(directory).resolve(strict=True)
    if target["instance"] == sibling["instance"] or target["generation"] == sibling["generation"]:
        raise ValueError("expected two independent runs")
    original, entries = resources(root, target)
    neighbor = resources(root, sibling)
    saved = saved_data(root, target), saved_data(root, sibling)
    roles = ("child", "parent", "supervisor")
    pids = {original[role]["pid"] for role in roles}
    if len(pids) != 3 or min(pids) <= 1 or any(neighbor[0][role]["pid"] in pids for role in roles):
        raise RuntimeError("ambiguous fixture processes")
    base = root / "instances" / target["instance"]
    endpoints = [root / (target["generation"] + suffix)
                 for suffix in (".manage.sock", ".live.sock", ".peer")]
    fault = root / f"withheld-identity-{original['child']['pid']}"

    def check(confirmed):
        current = fixture(root, target)
        if (any(current[key] != value for key, value in original.items()) or
                resources(root, sibling) != neighbor or
                (saved_data(root, target), saved_data(root, sibling)) != saved):
            raise RuntimeError("process, endpoint or saved data changed")
        expected = ("exited", "complete") if confirmed else ("stopping", "blocked")
        if ((current["stage"], current["cleanup"]) != expected or
                current["storage"] != "retained" or current["reason"] != "requested" or
                (current["evidence"]["confirmed_ms"] is not None) != confirmed or
                os.path.lexists(root / "trash" / target["instance"])):
            raise RuntimeError("unexpected exit publication")
        paths = [base, base / "home", base / "state"]
        if confirmed:
            if any(os.path.lexists(path) for path in endpoints):
                raise RuntimeError("confirmed generation retained endpoints")
        else:
            paths.extend(endpoints)
        for path, identity in zip(paths, entries):
            info = path.lstat()
            if identity != (info.st_dev, info.st_ino):
                raise RuntimeError("an owned entry was replaced")
        if any(os.path.lexists(root / (".pending-" + p.name)) for p in endpoints):
            raise RuntimeError("unexpected endpoint withdrawal")

    # Fault injection is per PID and per temporary engine root. Verify real
    # process exit independently even when the engine cannot confirm it yet.
    fault.touch(exist_ok=False)
    try:
        stop()
        until(lambda: all(image(pid) is None for pid in pids), timeout=10)
        check(False)
        blocked()
        check(False)
    finally:
        fault.unlink()
    recover()
    check(True)


def main(directory, instance, generation, other, other_generation):
    if Path(directory).name != "private-state":
        raise ValueError("expected an isolated SDK test root")
    exercise(directory, dict(instance=instance, generation=generation),
             dict(instance=other, generation=other_generation),
             lambda: phase("stop"), lambda: phase("blocked"), lambda: phase("recover"))


if __name__ == "__main__":
    main(*sys.argv[1:])
