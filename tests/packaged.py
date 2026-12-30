"""Exercise an immutable local package from an unrelated working directory."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile

ROOT=Path(__file__).resolve().parents[1]
FIXTURES=("swift-uikit","swiftui","normal","react-native")

# Deny audited Python file access in the client only. The engine is a
# separate executable. This is a regression check, not an OS sandbox.
CLIENT_GUARD = """
import os, runpy, sys
state = os.path.realpath(os.environ['APPSIM_RUST_ROOT'])
def guard(event, args):
    if event in ('open', 'os.listdir', 'os.scandir') and isinstance(args[0], (str,bytes)):
        path = os.path.realpath(os.fsdecode(args[0]))
        if os.path.commonpath([path,state]) == state:
            raise PermissionError('private engine state is unavailable to the client')
sys.addaudithook(guard)
try:
    open(os.path.join(state,'registry.sqlite'), 'rb')
except PermissionError as e:
    assert str(e).startswith('private engine state')
else:
    raise AssertionError('missing access guard')
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name='__main__')
"""


def manifest(apps):
    return {(app, path.relative_to(app)): hashlib.sha256(path.read_bytes()).digest()
            for app in apps for path in app.rglob("*") if path.is_file()}


def verify_cleanup(state, expected_runs):
    # Only the independent observer reads the private inventory.
    if {entry.name for entry in state.iterdir()} != {"locks","trash","instances","registry.sqlite"}:
        raise AssertionError("unexpected resources in the engine root")
    if any((state/"instances").iterdir()) or any((state/"trash").iterdir()):
        raise AssertionError("application data remains after disposal")
    with closing(sqlite3.connect((state/"registry.sqlite").as_uri()+"?mode=ro",uri=True)) as db:
        records = [json.loads(row[0]) for row in db.execute("SELECT record FROM instances")]
        if len(records) != expected_runs or any(
                r["stage"] != "exited" or r["cleanup"] != "complete" or r["storage"] != "disposed"
                for r in records):
            raise AssertionError("unaccounted launch or incomplete cleanup")
        if db.execute("SELECT count(*) FROM operations WHERE state != 'complete'").fetchone()[0]:
            raise AssertionError("unresolved operation in package run")
    locks = {f"{r['instance']}.owner" for r in records}
    locks.update(f"{r['generation']}.{kind}" for r in records for kind in ("parent","gate"))
    files = list((state/"locks").iterdir())
    if locks != {p.name for p in files} or any(
            p.is_symlink() or not p.is_file() or p.stat().st_size for p in files):
        raise AssertionError("unexpected retained lock inventory")


def verify(package):
    expected={}
    for line in (package/"SHA256SUMS").read_text().splitlines():
        digest,name=line.split("  ",1)
        if name in expected or Path(name).is_absolute() or ".." in Path(name).parts:
            raise ValueError("invalid package manifest")
        expected[name]=digest
    actual={}
    for path in package.rglob("*"):
        if path.is_symlink():
            raise ValueError("unexpected symbolic link")
        if path.is_file() and path.name!="SHA256SUMS":
            actual[str(path.relative_to(package))]=hashlib.sha256(path.read_bytes()).hexdigest()
    if actual!=expected:
        raise ValueError("package content mismatch")
    guides = ("README", "protocol", "visual", "tools", "app-data", "audio-output", "biometrics",
              "bluetooth", "diagnostics", "extended-profiles", "metro", "motion",
              "network-flows", "reader", "regional-clock", "sample-libraries", "user-notifications")
    for doc in ["viewer/README.md", "docs/integration.md", *(f"docs/rust-foundation/{name}.md" for name in guides)]:
        if not (package/"share/appsim"/doc).read_text(encoding="utf-8").startswith("# "):
            raise ValueError("missing guide in the package")
    for name in ("counter.py", "counter.rs", "counter.swift", "inspect.mjs", "pix_checkout.py",
                 "metro-logs.mjs", "reader.rs",
                 "record_audio.py", "record_audio.swift"):
        example = Path("examples") / name
        if (package/"share/appsim"/example).read_bytes() != (ROOT/example).read_bytes():
            raise ValueError("packaged example does not match the input sources")
    inventory=json.loads((package/"inventory.json").read_bytes())
    for binary in ("appsim","appsim-viewer"):
        if actual["bin/"+binary]!=inventory["artifacts"][binary]["sha256"]:
            raise ValueError("executable mismatch")
    subprocess.run([package/"bin/appsim-viewer","--self-test"],check=True,timeout=20)
    print(f"Verified {len(actual)} files and {len(inventory['crates'])} dependency records",flush=True)


def run(package, sdk, modes):
    verify(package)
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="appsim-package-check-") as directory:
        root=Path(directory)
        install=root/"installed"
        shutil.copytree(package,install)
        binary=install/"bin/appsim"
        rust=root/"counter"
        shutil.copy2(sdk,rust)
        python=install/"share/appsim/examples/counter.py"
        home=root/"home"
        home.mkdir(mode=0o700)
        empty=root/"no-tools"
        empty.mkdir()
        state=root/"private-state"
        env=dict(PATH=str(empty),HOME=str(home),LANG="en_US.UTF-8",
                 APPSIM_RUST_ROOT=str(state),DEVELOPER_DIR=str(root/"no-developer-tools"))
        apps=[]
        for mode in (*modes,"inert"):
            dest=root/mode/"Counter.app"
            shutil.copytree(ROOT/"build/fixtures"/mode/"Counter.app",dest)
            apps.append(dest)
        before=manifest(apps)
        runs=0
        for client in ([rust],[sys.executable,"-I","-B","-c",CLIENT_GUARD,python]):
            for targets,renewal,negative in ((apps[:1],True,False),(apps[1:-1],False,False),
                                             (apps[-1:],False,True)):
                env["APPSIM_VERIFY_LEASE"]="1" if renewal else "0"
                process=subprocess.run([*client,binary,*targets],env=env,cwd="/private/tmp",
                                       capture_output=True,text=True,timeout=180)
                if negative:
                    if process.returncode==0 or "effect missing" not in process.stderr.replace("_"," "):
                        raise AssertionError(f"unexpected negative control: {process.stderr[-500:]}")
                    print("Inert interaction failed the client assertion as expected",flush=True)
                elif process.returncode:
                    raise AssertionError(process.stderr[-1000:])
                else:
                    if renewal and "past the original lease" not in process.stdout:
                        raise AssertionError("missing post-renewal UI observation")
                    print(process.stdout,flush=True)
                runs+=len(targets)
                verify_cleanup(state,runs)
                if manifest(apps)!=before:
                    raise AssertionError("changed source bundle")
        proof=root/"client_recovery.py"
        shutil.copy2(ROOT/"tests/client_recovery.py",proof)
        subprocess.run([sys.executable,"-I","-B","-c",CLIENT_GUARD,proof,python,binary,apps[0]],
                       env=env,cwd="/private/tmp",check=True,timeout=160)
        verify_cleanup(state,runs+1)
        if manifest(apps)!=before:
            raise AssertionError("recovery changed the source")
        verify(install)


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("package",type=Path)
    parser.add_argument("--sdk",type=Path,default=ROOT/"target/release/examples/counter")
    parser.add_argument("--native-only",action="store_true")
    opts=parser.parse_args()
    run(opts.package.resolve(),opts.sdk.resolve(),FIXTURES[:3] if opts.native_only else FIXTURES)
