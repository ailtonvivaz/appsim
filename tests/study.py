"""Bounded local study with independent process checks and known UI outcomes."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed, wait
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import threading
import time

from lifecycle import CLI, ROOT, Client, EngineError, Run, center, count_fds, image, node


def observe(runs):
    pids = []
    descriptors = []
    for run in runs:
        record = run.observer.record()
        for role in ("supervisor","parent","child"):
            pid = record[role]["pid"]
            expected = CLI if role != "child" else (
                run.observer.root / "instances" / record["instance"] / "app.app" / record["executable"])
            if image(pid) != expected:
                raise AssertionError("process mismatch")
            descriptors.append(count_fds(pid))
            pids.append(pid)
    if len(set(pids)) != len(runs)*3:
        raise AssertionError("nonunique process")
    rows = subprocess.check_output(["/bin/ps","-p",",".join(map(str,pids)),"-o","rss=,pcpu="],text=True)
    values = [line.split() for line in rows.splitlines()]
    if len(values) != len(pids):
        raise AssertionError("missing process sample")
    return dict(processes=len(values), descriptors=sum(descriptors),
                rss_mib=round(sum(int(v[0]) for v in values)/1024,1),
                summed_cpu_pct=round(sum(float(v[1]) for v in values),1))


def times(values):
    return dict(n=len(values),p50_ms=round(statistics.median(values)*1000),
                p95_ms=round(sorted(values)[math.ceil(.95*len(values))-1]*1000),
                max_ms=round(max(values)*1000))


def study(width, cycles, effects, fixture):
    bundle = ROOT / "build/fixtures" / fixture / "Counter.app"
    with tempfile.TemporaryDirectory(prefix="appsim-study-",dir=ROOT/"build") as directory:
        root = Path(directory)
        os.environ["APPSIM_RUST_ROOT"] = directory
        client = Client(CLI)
        build = client.manage("inspect",args={"path":str(bundle)})["build"]
        starts, stops, observations = [], [], []
        unexpected_changes = missing_changes = attempts = 0
        begin = time.monotonic()
        journal = root/"registry.sqlite-journal"
        unlinked = []
        finished = threading.Event()
        def sample_journal():
            while not finished.wait(.0005):
                try:
                    if journal.lstat().st_nlink == 0:
                        unlinked.append(True)
                except FileNotFoundError:
                    pass
        observer = threading.Thread(target=sample_journal,daemon=True)
        if width >= 8:
            observer.start()
        for offset in range(0,cycles,width):
            runs = []
            def start(i):
                before = time.monotonic()
                args = dict(build=build,path=str(bundle),name=f"counter-{i}")
                run = Run(client,client.manage("launch",args=args,ticket=client.reserve()),root)
                runs.append(run)
                run.ready()
                starts.append(time.monotonic() - before)
                return run

            def exercise(run,index):
                before = run.call("tree")
                if node(before,"count")["label"]!="0":
                    raise AssertionError("initial state leaked")
                next_renewal = time.monotonic() + 7
                expected, extra, missing, observed = 0,0,0,0
                for turn in range(index,effects,cycles):
                    if time.monotonic() >= next_renewal:
                        run.manage("renew",ticket=client.reserve())
                        next_renewal = time.monotonic()+7
                    # Alternate a positive and a known negative in each run.
                    identifier = ("increment","inert","increment","disabled","increment","covered")[
                        ((turn//cycles)+index)%6]
                    x,y = center(node(before,identifier))
                    started = time.monotonic()
                    ticket = None
                    try:
                        ticket = client.reserve()
                        receipt = run.call("touch", dict(x=x,y=y,revision=before["geometry"]["revision"]), ticket)
                    except EngineError as error:
                        # Collect independent observations and fail the study.
                        # Neither retry a mutation nor print tickets or credentials.
                        evidence = dict(index=index, turn=turn, control=identifier, before=expected,
                                        error=str(error), elapsed_ms=round((time.monotonic()-started)*1000))
                        if ticket is not None:
                            try:
                                evidence["operation"] = client.manage("operation", ticket=ticket)["state"]
                            except EngineError as problem:
                                evidence["operation_error"] = str(problem)
                        try:
                            status = run.manage("status")
                            evidence.update({key:status.get(key) for key in ("stage","health","reason")})
                        except EngineError as problem:
                            evidence["status_error"] = str(problem)
                        try:
                            evidence["after"] = int(node(run.call("tree"),"count")["label"])
                        except EngineError as problem:
                            evidence["observation_error"] = str(problem)
                        print(json.dumps(evidence), flush=True)
                        raise
                    if not receipt.get("dispatched"):
                        raise AssertionError("unconfirmed dispatch")
                    before = run.call("tree")
                    value = int(node(before,"count")["label"])
                    if identifier == "increment":
                        missing += (value != expected+1)
                    else:
                        extra += (value != expected)
                    expected = value
                    observed += 1
                run.disconnect()
                return observed,extra,missing

            def close(run):
                before = time.monotonic()
                run.manage("stop")
                run.client.wait(run.target,lambda s: s["stage"]=="exited" and s["cleanup"]=="complete",limit=6)
                stops.append(time.monotonic()-before)
                run.cleanup()

            with ThreadPoolExecutor(max_workers=min(4,width)) as pool:
                try:
                    admissions = [pool.submit(start,i) for i in range(offset,min(offset+width,cycles))]
                    wait(admissions)
                    batch = [task.result() for task in admissions]
                    if len(client.manage("list"))!=len(batch):
                        raise AssertionError("missing run")
                    for run in batch:
                        run.manage("renew",ticket=client.reserve())
                    sample = offset == 0 or offset + len(batch) == cycles
                    if sample:
                        observations.append(dict(offset=offset, phase="before", **observe(batch)))
                    with ThreadPoolExecutor(max_workers=len(batch)) as drivers:
                        pending = [drivers.submit(exercise,run,offset+i) for i,run in enumerate(batch)]
                        for task in as_completed(pending):
                            count,extra,miss = task.result()
                            attempts += count
                            unexpected_changes += extra
                            missing_changes += miss
                    if sample:
                        observations.append(dict(offset=offset, phase="after", **observe(batch)))
                    list(pool.map(close,batch))
                    runs.clear()
                finally:
                    for run in runs:
                        run.cleanup()
            if (list((root/"instances").iterdir()) or list((root/"trash").iterdir()) or
                    list(root.glob("*.sock")) or list(root.glob("*.peer")) or client.manage("list")):
                raise AssertionError("residual runtime resources")
            if offset and (offset+width)%100==0:
                print(f"{len(stops)} closures independently checked",flush=True)
        finished.set()
        if observer.is_alive():
            observer.join()
        if client.manage("inspect",args={"path":str(bundle)})["build"]!=build:
            raise AssertionError("source was modified")
        print(json.dumps(dict(mode=fixture,simultaneous=width,launch=times(starts),stop=times(stops),
            duration_s=round(time.monotonic()-begin,2),samples=observations,interactions=attempts,
            unexpected_effects=unexpected_changes,missing_effects=missing_changes,unlinked_journal_samples=len(unlinked),
            retained_lock_files=len(list((root/"locks").iterdir())),
            registry_bytes=(root/"registry.sqlite").stat().st_size,fixture=build),indent=2))
        if unexpected_changes or missing_changes or attempts!=effects or len(stops)!=cycles:
            raise AssertionError("study incomplete or mismatched")


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--instances",type=int,default=2)
    p.add_argument("--cycles",type=int)
    p.add_argument("--effects",type=int,default=12)
    p.add_argument("--fixture", choices=("normal", "swift-uikit"), default="normal",
                   help="Synchronous UIKit counter for immediate post-dispatch observations")
    options=p.parse_args()
    cycles=options.cycles or options.instances
    if not 1<=options.instances<=16 or not options.instances<=cycles<=1000 or not 0<=options.effects<=10000:
        p.error("expected 1-16 simultaneous, up to 1000 total instances and up to 10000 effects")
    study(options.instances,cycles,options.effects,options.fixture)
