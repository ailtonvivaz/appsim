"""Assemble an ad hoc signed local evaluation package. Never uploads anything."""
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PLATFORM = "aarch64-apple-darwin"


def output(*args, **kwargs):
    return subprocess.check_output(args,cwd=ROOT,text=True,**kwargs).strip()


def fingerprint(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _check_unchanged(before, after):
    if (not os.path.samestat(before, after) or before.st_mode != after.st_mode
            or before.st_ctime_ns != after.st_ctime_ns):
        raise RuntimeError("existing package changed during verification")


def _check_entry(stage, name, before, parent_fd=None):
    """Walk the trusted stage and inspect each destination entry without following links."""
    expected = stage.lstat()
    directory = stat.S_ISDIR(expected.st_mode)
    if before.st_mode != expected.st_mode:
        raise RuntimeError(f"unexpected package entry type or permissions at {stage.name}")
    if not directory and (not stat.S_ISREG(before.st_mode) or before.st_nlink != 1
                          or before.st_size != expected.st_size):
        raise RuntimeError(f"existing package differs at {stage.name}")

    # A replacement between stat and open must not redirect reads or block on a FIFO.
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(name, flags | (os.O_DIRECTORY if directory else 0), dir_fd=parent_fd)
    try:
        _check_unchanged(before, os.fstat(fd))
        if directory:
            children = {path.name: path for path in stage.iterdir()}
            if set(os.listdir(fd)) != children.keys():
                raise RuntimeError(f"unexpected package layout at {stage.name}")
            for child, path in children.items():
                info = os.stat(child, dir_fd=fd, follow_symlinks=False)
                _check_entry(path, child, info, fd)
        else:
            with os.fdopen(fd, "rb", closefd=False) as source:
                if source.read(expected.st_size + 1) != stage.read_bytes():
                    raise RuntimeError(f"existing package differs at {stage.name}")
        _check_unchanged(before, os.stat(name, dir_fd=parent_fd, follow_symlinks=False))
    finally:
        os.close(fd)


def install_package(stage, final):
    try:
        info = final.lstat()
    except FileNotFoundError:
        # A normal rename may silently replace an empty directory created
        # by another process between the lookup and the install.
        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
        rename.restype = ctypes.c_int
        rename_excl = 0x00000004  # Darwin <sys/stdio.h>, RENAME_EXCL
        if rename(os.fsencode(stage), os.fsencode(final), rename_excl) == 0:
            return
        error = ctypes.get_errno()
        if error != errno.EEXIST:
            raise OSError(error, os.strerror(error))
        info = final.lstat()
    _check_entry(stage, final, info)


def build():
    # Avoid recording the developer's checkout or home in the packaged executable.
    flags = [f"--remap-path-prefix={ROOT}=appsim", f"--remap-path-prefix={Path.home()}=home"]
    environment = dict(os.environ,CARGO_ENCODED_RUSTFLAGS="\x1f".join(flags),
                       CARGO_TARGET_DIR=str(ROOT/"build/package-target"))
    log = output("cargo","build","--offline","--locked","--release","--bin","appsim",
                 "--message-format=json",env=environment)
    metadata = json.loads(output("cargo","metadata","--offline","--locked","--format-version=1",
                                 "--filter-platform",PLATFORM,env=environment))
    packages = {p["id"]:p for p in metadata["packages"]}
    project = metadata["resolve"]["root"]
    used = set()
    native = binary = None
    for line in log.splitlines():
        item = json.loads(line)
        if item["reason"]=="compiler-artifact":
            if item["package_id"]!=project:
                used.add(item["package_id"])
            elif item["target"]["kind"]==["bin"]:
                binary = Path(item["executable"])
        if item["reason"]=="build-script-executed" and item["package_id"]==project:
            native = Path(item["out_dir"])
    if not binary or not native or not used:
        raise RuntimeError("missing build evidence")
    return packages[project]["version"],binary,native,[packages[key] for key in sorted(used)]


def inventory(paths):
    records = {}
    for path in paths:
        subprocess.run(["/usr/bin/codesign","--verify","--strict",path],check=True)
        dependencies = [row.strip().split(" (compatibility")[0]
                        for row in output("otool","-L",path).splitlines()[1:]]
        if any(not dep.startswith(("/usr/lib/","/System/","@rpath/")) for dep in dependencies):
            raise RuntimeError(f"unexpected linkage for {path.name}")
        if os.fsencode(Path.home()) in path.read_bytes():
            raise RuntimeError(f"developer path in {path.name}")
        records[path.name] = dict(sha256=fingerprint(path),libraries=dependencies)
    return records


def notices(directory,packages):
    legal = directory/"licenses"
    legal.mkdir()
    entries = []
    for item in sorted(packages,key=lambda p:(p["name"],p["version"])):
        source = Path(item["manifest_path"]).parent
        label = item["name"]+"-"+item["version"]
        files = sorted(f for f in source.iterdir()
                       if f.name.lower().startswith(("license","licence","copying","notice")) and f.is_file())
        if not files or not item["license"]:
            raise RuntimeError(f"check notices for {label}")
        dest = legal/label
        dest.mkdir()
        for path in files:
            shutil.copyfile(path,dest/path.name)
        entries.append(dict(name=item["name"],version=item["version"],license=item["license"],
                            files=[str((dest/p.name).relative_to(directory)) for p in files]))
    rust = Path(output("rustc","--print","sysroot"))/"share/doc/rust"
    shutil.copytree(rust/"licenses",legal/"rust/licenses")
    shutil.copyfile(rust/"COPYRIGHT-library.html",legal/"rust/COPYRIGHT-library.html")
    return entries


def main():
    version,engine,native,packages = build()
    output("bash","viewer/build.sh")
    viewer = ROOT/"build/viewer/appsim-viewer"
    linkage = inventory([engine,viewer,native/"launcher",native/"agent.dylib"])
    base = ROOT/"build/packages"
    base.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=base) as tmp:
        stage = Path(tmp)/"package"
        (stage/"bin").mkdir(parents=True)
        shutil.copy2(engine,stage/"bin/appsim")
        shutil.copy2(viewer,stage/"bin/appsim-viewer")
        for file in ("LICENSE","NOTICE"):
            shutil.copyfile(ROOT/file,stage/file)
        for path in ["docs/integration.md", "docs/rust-foundation/README.md",
                     "docs/rust-foundation/protocol.md","docs/rust-foundation/visual.md",
                     "viewer/README.md","examples/counter.py","examples/counter.rs",
                     "examples/counter.swift", "examples/inspect.mjs", "examples/pix_checkout.py",
                     "docs/rust-foundation/app-data.md",
                     "docs/rust-foundation/audio-output.md",
                     "docs/rust-foundation/biometrics.md",
                     "docs/rust-foundation/bluetooth.md",
                     "docs/rust-foundation/diagnostics.md",
                     "docs/rust-foundation/extended-profiles.md",
                     "docs/rust-foundation/metro.md",
                     "docs/rust-foundation/motion.md",
                     "docs/rust-foundation/network-flows.md",
                     "docs/rust-foundation/reader.md",
                     "docs/rust-foundation/regional-clock.md",
                     "docs/rust-foundation/sample-libraries.md",
                     "docs/rust-foundation/tools.md",
                     "docs/rust-foundation/user-notifications.md",
                     "examples/metro-logs.mjs",
                     "examples/reader.rs",
                     "examples/record_audio.py",
                     "examples/record_audio.swift"]:
            dest = stage/"share/appsim"/path
            dest.parent.mkdir(parents=True,exist_ok=True)
            shutil.copyfile(ROOT/path,dest)
        summary = dict(version=version,platform=PLATFORM,qualification="local evaluation only",
                       rust=output("rustc","--version"),artifacts=linkage,
                       embedded=["launcher","agent.dylib"],system_tools=["/usr/bin/codesign"],
                       crates=notices(stage,packages))
        (stage/"inventory.json").write_text(json.dumps(summary,indent=2,sort_keys=True)+"\n")
        files = sorted(p for p in stage.rglob("*") if p.is_file())
        checksums = "".join(f"{fingerprint(p)}  {p.relative_to(stage)}\n" for p in files)
        (stage/"SHA256SUMS").write_text(checksums)
        name = f"appsim-{version}-{PLATFORM}-"+fingerprint(stage/"SHA256SUMS")[:12]
        final = base/name
        install_package(stage, final)
        print(final)


if __name__=="__main__":
    main()
