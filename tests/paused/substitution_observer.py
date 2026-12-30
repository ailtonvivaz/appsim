"""Substitute only verified, offline fixture entries. The pipes carry phase names."""
import os
from pathlib import Path
import select
import socket
import stat
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "owners"))
from authority_observer import active, fixture, phase, retired
from lifecycle import until


MARKER = b"synthetic-substitution-sentinel"


def same(path, expected):
    info = path.lstat()
    if not os.path.samestat(info, expected) or info.st_mode != expected.st_mode:
        raise RuntimeError("entry identity changed")


def intact(path, expected, data):
    same(path, expected)
    if path.read_bytes() != data:
        raise RuntimeError("fixture marker changed")


def endpoint(root, record, scratch, name, attempts):
    kind = "live" if name == "terminal" else name
    path = root / f"{record['generation']}.{kind}.sock"
    saved = scratch / "original-socket"
    if name == "terminal":
        if os.path.lexists(path):
            raise RuntimeError("endpoint still present after exit")
    else:
        expected = record["endpoints"][0 if kind == "manage" else 1]
        original = path.lstat()
        if (not stat.S_ISSOCK(original.st_mode) or original.st_nlink != 1 or
                (original.st_dev, original.st_ino) != (expected["device"], expected["inode"])):
            raise RuntimeError("unexpected fixture endpoint")
        path.rename(saved)
    substitute = None
    try:
        with socket.socket(socket.AF_UNIX) as listener:
            # Relative names fit Darwin's sun_path even with long temp roots.
            # Only this single-threaded observer changes its working directory.
            previous = os.getcwd()
            try:
                os.chdir(root)
                listener.bind(path.name)
            finally:
                os.chdir(previous)
            path.chmod(0o700)
            substitute = path.lstat()
            listener.listen(8)
            listener.settimeout(3)
            phase(name)
            # Require one EOF for every attempted exchange. Never retain,
            # print or forward any part of a request, even on failure.
            for _ in range(attempts):
                with listener.accept()[0] as connection:
                    connection.settimeout(2)
                    if connection.recv(1, socket.MSG_PEEK):
                        raise RuntimeError("substitute received client bytes")
            if select.select([listener], [], [], 0)[0]:
                raise RuntimeError("unexpected connection to substitute")
            same(path, substitute)
    finally:
        if substitute is not None and os.path.lexists(path):
            same(path, substitute)
            path.unlink()
        if name != "terminal":
            same(saved, original)
            saved.rename(path)
            same(path, original)


def storage(root, record):
    base = root / "instances" / record["instance"]
    if os.path.lexists(root / "trash" / record["instance"]):
        raise RuntimeError("unexpected disposal intent")
    for key, path in (("storage_id", base), ("home_id", base / "home"), ("state_id", base / "state")):
        info = path.lstat()
        if (not stat.S_ISDIR(info.st_mode) or
                record[key] != dict(dev=info.st_dev, ino=info.st_ino)):
            raise RuntimeError("wrong fixture storage")
    return base


def replace_directory(root, record, scratch, name):
    base = storage(root, record)
    path = base if name == "instance" else base / name
    original = path.lstat()
    saved = scratch / "retained"
    replacement = scratch / ("foreign-" + name)
    replacement.mkdir(mode=0o700)
    marker = replacement / "sentinel"
    marker.write_bytes(MARKER)
    foreign, sentinel = replacement.lstat(), marker.lstat()
    path.rename(saved)
    try:
        replacement.rename(path)
        phase(name)
        same(path, foreign)
        same(saved, original)
        intact(path / "sentinel", sentinel, MARKER)
        if set(path.iterdir()) != {path / "sentinel"}:
            raise RuntimeError("unexpected writes to replacement")
    finally:
        if os.path.lexists(path):
            same(path, foreign)
            path.rename(replacement)
        saved.rename(path)
    phase(name + "-restored")
    storage(root, record)
    intact(marker, sentinel, MARKER)
    return marker, sentinel


def main(directory, instance, generation, other, other_generation):
    root = Path(directory).resolve(strict=True)
    if root.name != "private-state" or instance == other or generation == other_generation:
        raise ValueError("expected separate fixture generations")
    subject, record = fixture(root, instance, generation)
    sibling, control = fixture(root, other, other_generation)
    if not record["offline"] or not control["offline"]:
        raise RuntimeError("expected offline fixtures")
    active(root, record)
    active(root, control)
    sibling_paths = [root / f"{other_generation}.{suffix}" for suffix in ("manage.sock", "live.sock", "peer")]
    neighbors = {path: path.lstat() for path in sibling_paths}

    def check_sibling():
        active(root, control)
        current = sibling.record()
        if any(current[key] != control[key] for key in ("child", "parent", "supervisor", "generation")):
            raise RuntimeError("sibling identity changed")
        for path, info in neighbors.items():
            same(path, info)

    with tempfile.TemporaryDirectory(dir=root) as directory:
        scratch = Path(directory)
        marker = scratch / "capture-sentinel"
        marker.write_bytes(MARKER)
        outside = marker.lstat()
        link = root / "capture-destination"
        link.symlink_to(marker)
        original_link = link.lstat()
        try:
            endpoint(root, record, scratch, "live", 4)
            active(root, record)
            intact(marker, outside, MARKER)
            phase("live-restored")
            intact(marker, outside, MARKER)
        finally:
            same(link, original_link)
            link.unlink()
        check_sibling()
        endpoint(root, record, scratch, "manage", 2)
        active(root, record)
        check_sibling()
        phase("manage-restored")
        until(subject.gone)
        endpoint(root, record, scratch, "terminal", 0)
        base = storage(root, record)
        retained = base / "home/Documents/retained-marker"
        with retained.open("xb") as file:
            file.write(b"retained")
        original = retained.lstat()
        foreign = []
        for name in ("home", "state", "instance"):
            foreign.append(replace_directory(root, record, scratch, name))
            intact(retained, original, b"retained")
            check_sibling()
        phase("dispose")
        retired(subject)
        if os.path.lexists(base) or os.path.lexists(root / "trash" / instance):
            raise RuntimeError("subject storage still present")
        for path, sentinel in [(marker, outside), *foreign]:
            intact(path, sentinel, MARKER)
        check_sibling()
        phase("subject-gone")
        retired(sibling)
        if any((root / "instances").iterdir()) or any((root / "trash").iterdir()):
            raise RuntimeError("unexpected storage residue")
        phase("finished")


if __name__ == "__main__":
    main(*sys.argv[1:])
