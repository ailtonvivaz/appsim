"""Measure one continuously owned generation with periodic independent observations."""
import argparse
from collections import deque
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time

from lifecycle import CLI, ROOT, Client, EngineError, Run, center, node
from counter import exchange, initial_tree, observe_marker
from study import observe, times
from viewer import viewer_path


MAX_SECONDS = 86_400
MIN_INTERVAL = 5
PROBE_SECONDS = 3
# Preserve the original, exact latency quantiles even at the maximum sample rate.
# Two actions per interval, including the first and final sample.
MAX_EVENTS = 2 * (MAX_SECONDS // MIN_INTERVAL + 2)
SAFE_CODES = frozenset("""
    reserved preparing starting running stopping exited unknown unavailable channel_ready
    interactive stalled no_surface disconnected requested owner_expired launch_timeout
    parent_lost supervisor_lost app_exit channel_lost expired not_running not_ready
    stale_generation stale_geometry denied deadline busy conflict invalid_request
    outside_surface ui_stalled outcome_unknown invalid_agent_response capture_failed
    stream_failed identity_unavailable unsafe_storage cleanup_blocked storage_failed
    io_failed unsupported oversize incompatible invalid_transfer capture_integrity
    unexpected_counter counter_changed_during_capture marker_did_not_converge
    counter_not_ready invalid_png wrong_reply wrong_binding ambiguous_reply
    canceled invalid_build build_changed not_found no_focus unknown_command agent_exception
    unconfirmed_dispatch unexpected_observation missing_lease_expiry media_check_failed
    state_changed_on_reconnect generation_or_process_changed incomplete_run
    residual_runtime_resources source_changed process_mismatch nonunique_process missing_process_sample
""".split())


def safe_code(value):
    if value is None:
        return None
    return value if isinstance(value, str) and value in SAFE_CODES else "other"


def error_code(error):
    # Exceptions can contain entire replies, subprocess arguments or filenames.
    if isinstance(error, EngineError):
        return safe_code(str(error))
    if isinstance(error, AssertionError):
        return safe_code(str(error).replace(" ", "_"))
    return type(error).__name__


def read_only(client, target, command, deadline):
    """Use a fresh bridge, with a wall clock bound even if the bridge stops answering."""
    live = command == "tree"
    if time.monotonic() >= deadline:
        raise EngineError("deadline")
    proc = client.process("control" if live else "request")
    timer = threading.Timer(max(0, deadline - time.monotonic()), proc.kill)
    timer.start()
    try:
        with proc:
            if live:
                exchange(proc, 2, client.auth, "hello", target, timeout_ms=500)
            return exchange(proc, 2 if live else 1, client.auth, command, target, timeout_ms=750)
    finally:
        timer.cancel()
        timer.join()


def probe(run, reader, report, failed_at):
    deadline = failed_at + PROBE_SECONDS
    try:
        status = read_only(run.client, run.target, "status", min(deadline, failed_at + 1))
        for key in ("health", "stage", "reason"):
            report[key] = safe_code(status.get(key))
    except Exception as error:
        report["status_error"] = error_code(error)
    # Only observations may repeat. A successful read never rescues a failed action.
    while time.monotonic() < deadline:
        try:
            tree = read_only(reader or run.client, run.target, "tree", deadline)
            label = node(tree, "count")["label"]
            if not (isinstance(label, str) and label.isascii() and label.isdecimal()
                    and len(label) <= 6):
                raise EngineError("unexpected_counter")
            observed_at = time.monotonic()
            if observed_at > deadline:
                raise EngineError("deadline")
            report.update(observed=int(label), recovery_ms=round((observed_at - failed_at) * 1000))
            break
        except Exception as error:
            report["observation_error"] = error_code(error)
            if report["observation_error"] not in ("busy", "deadline", "ui_stalled", "disconnected"):
                break
            time.sleep(min(.1, max(0, deadline - time.monotonic())))
    report["probe_ms"] = round((time.monotonic() - failed_at) * 1000)


class Progress:
    def __init__(self):
        self.start = self.started = time.monotonic()
        self.samples = self.expected = 0
        self.actions = self.renewals = 0
        self.reader = None
        self.failure = None
        self.cleanup_errors = {}
        self.cleanup_ms = None
        self.lock = threading.Lock()
        self.phase("setup")

    def phase(self, name, control=None):
        self.current = name, time.monotonic(), control

    def fail(self, error, run=None, context=None):
        with self.lock:
            if self.failure is not None:
                return
            phase, began, control = context or self.current
            now = time.monotonic()
            self.failure = dict(error=error_code(error), phase=phase, control=control,
                                samples=self.samples, expected=self.expected,
                                completed_actions=self.actions, renewals=self.renewals,
                                elapsed_s=round(now - self.started, 3), phase_ms=round((now - began) * 1000),
                                health=None, stage=None, reason=None, observed=None,
                                recovery_ms=None, recovery_limit_ms=PROBE_SECONDS * 1000)
        if run is not None:
            probe(run, self.reader, self.failure, now)

    def finish(self, phase, action, run=None):
        self.phase(phase)
        try:
            action()
        except BaseException as error:
            self.fail(error, run)
            self.cleanup_errors[phase] = error_code(error)


def identity(run):
    record = run.observer.record()
    return tuple(record[k] for k in ("generation", "supervisor", "parent", "child"))


def check_video(payload):
    with tempfile.TemporaryDirectory(prefix="appsim-media-") as scratch:
        result = subprocess.run([viewer_path(), CLI, "--check"], input=json.dumps(payload) + "\n",
                                text=True, capture_output=True, cwd=scratch, timeout=25)
        if (result.returncode or payload["auth"] in result.stdout + result.stderr or
                "Decoded H.264 keyframe 1206 × 2622 at 3x" not in result.stdout or
                "Verified PNG 1206 × 2622 at 3x in memory" not in result.stdout or
                any(Path(scratch).iterdir())):
            raise AssertionError("media check failed")


def exercise(run, reader, payload, seconds, interval, progress):
    stop = threading.Event()
    renewals, interactions, media = (deque(maxlen=MAX_EVENTS) for _ in range(3))

    def heartbeat():
        while not stop.wait(8):
            start = time.monotonic()
            phase = "before_renewal"
            try:
                ticket = run.client.reserve()
                phase = "during_renewal"
                lease = run.manage("renew", ticket=ticket)
                phase = "after_renewal"
                if not isinstance(lease.get("expires_ms"), int):
                    raise AssertionError("missing lease expiry")
                renewals.append(time.monotonic() - start)
                progress.renewals += 1
            except Exception as error:
                stop.set()
                progress.fail(error, run, (phase, start, None))
                return

    worker = threading.Thread(target=heartbeat)
    progress.phase("identity")
    original = identity(run)
    worker.start()
    try:
        progress.phase("initial_observation")
        tree, _ = observe_marker(reader.call, initial_tree(reader.call), "0")
        before = observe([run])
        peak = {}
        started = progress.started = time.monotonic()
        end = started + seconds
        next_media = next_report = started
        while not stop.is_set():
            now = time.monotonic()
            final = now >= end
            negative = ("inert", "disabled", "covered")[progress.expected % 3]
            for control in ("increment", negative):
                if stop.is_set():
                    return
                start = time.monotonic()
                # Split Run.tap at the dispatch boundary to distinguish a failed
                # targeting read from a touch whose outcome is uncertain.
                progress.phase("before_action", control)
                source = run.call("tree")
                x, y = center(node(source, control))
                ticket = run.client.reserve()
                if stop.is_set():
                    return
                progress.phase("during_action", control)
                args = dict(x=x, y=y, revision=source["geometry"]["revision"])
                if not run.call("touch", args, ticket)["dispatched"]:
                    raise AssertionError("unconfirmed dispatch")
                progress.expected += int(control == "increment")
                progress.phase("after_action", control)
                previous, tree = tree, reader.call("tree")
                if (tree["sequence"] <= previous["sequence"] or tree["geometry"] != previous["geometry"]
                        or node(tree, "count")["label"] != str(progress.expected)):
                    raise AssertionError("unexpected observation")
                interactions.append(time.monotonic() - start)
                progress.actions += 1
            if stop.is_set():
                return
            if progress.expected == 1:
                progress.phase("before_media")
                tree, _ = observe_marker(reader.call, tree, "1")
            if now >= next_media or final:
                progress.phase("during_media")
                start = time.monotonic()
                check_video(payload)
                media.append(time.monotonic() - start)
                if stop.is_set():
                    return
                progress.phase("after_media")
                reader.disconnect()
                if node(reader.call("tree"), "count")["label"] != str(progress.expected):
                    raise AssertionError("state changed on reconnect")
                next_media += 300
            progress.phase("resources")
            if identity(run) != original:
                raise AssertionError("generation or process changed")
            current = observe([run])
            peak = {key: max(value, peak.get(key, value)) for key, value in current.items()}
            progress.samples += 1
            if now >= next_report or final:
                progress.phase("report")
                report = dict(elapsed_s=round(time.monotonic() - started, 2), samples=progress.samples,
                              actions=times(interactions), media=times(media), current=current,
                              renewals=len(renewals), registry_bytes=(
                                  run.observer.root / "registry.sqlite").stat().st_size)
                print(json.dumps(report), flush=True)
                next_report += 900
            if final:
                break
            progress.phase("interval")
            stop.wait(max(0, min(end, now + interval) - time.monotonic()))
    except BaseException as error:
        stop.set()
        progress.fail(error, run)
        raise
    finally:
        stop.set()
        worker.join()
    if progress.failure:
        return
    if (not renewals or len(renewals) != progress.renewals or
            len(interactions) != 2 * progress.samples):
        raise AssertionError("incomplete run")
    return dict(report, before=before, peak=peak, renewals=len(renewals), renewal_latency=times(renewals))


def disconnect(peer):
    bridge = peer.proc
    try:
        peer.disconnect()
    finally:
        # A broken bridge must not prevent owner cleanup through management.
        peer.proc = None
        if bridge is not None and bridge.poll() is None:
            bridge.kill()
            bridge.wait()


def soak(root, seconds, interval, progress):
    os.environ["APPSIM_RUST_ROOT"] = str(root)
    client = Client(CLI)
    path = str(ROOT / "build/fixtures/swift-uikit/Counter.app")
    build = launch = run = reader = None

    def verify():
        if (client.manage("list") or (run is not None and not run.observer.gone()) or
                any(any(root.glob(pattern)) for pattern in ("instances/*", "trash/*", "*.sock", "*.peer"))):
            raise AssertionError("residual runtime resources")
        if build is not None and client.manage("inspect", args={"path": path})["build"] != build:
            raise AssertionError("source changed")

    try:
        progress.phase("inspect")
        build = client.manage("inspect", args={"path": path})["build"]
        args = dict(path=path, build=build, name="soak", offline=True)
        progress.phase("launch")
        launch = client.reserve()
        target = client.manage("launch", args=args, ticket=launch)
        run = Run(client, target, root)
        progress.phase("readiness")
        run.ready()
        progress.phase("grants")
        observer = run.manage("grant", args={"role": "observer"})["auth"]
        driver = run.manage("grant", args={"role": "driver"})["auth"]
        progress.reader = Client(CLI, observer)
        reader = Run(progress.reader, run.target, root)
        payload = dict(run.target, auth=driver, build=build)
        result = exercise(run, reader, payload, seconds, interval, progress)
    except BaseException as error:
        progress.fail(error, run)
    finally:
        started = time.monotonic()
        if launch and run is None:
            # Recover a lost admission reply without resubmitting the launch.
            def recover():
                nonlocal run
                receipt = client.manage("operation", ticket=launch)
                if receipt.get("instance") and receipt.get("generation"):
                    run = Run(client, receipt, root)

            progress.finish("recover_launch", recover)
        if reader is not None:
            progress.finish("close_reader", lambda: disconnect(reader), run)
        if run is not None:
            progress.finish("close_owner", lambda: disconnect(run), run)
            progress.finish("cleanup", run.cleanup, run)
        progress.finish("verify_cleanup", verify, run)
        progress.cleanup_ms = round((time.monotonic() - started) * 1000)
    if not progress.failure:
        return dict(result, fixture=build)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=600)
    parser.add_argument("--interval", type=int, default=30)
    options = parser.parse_args()
    if not 15 <= options.seconds <= MAX_SECONDS or not MIN_INTERVAL <= options.interval <= 300:
        parser.error("use 15–86400 seconds and an interval of 5–300 seconds")
    progress = Progress()
    try:
        with tempfile.TemporaryDirectory(prefix="appsim-soak-", dir=ROOT / "build") as directory:
            result = soak(Path(directory), options.seconds, options.interval, progress)
            progress.phase("release_workspace")
    except BaseException as error:
        progress.fail(error)
        progress.cleanup_errors["workspace"] = error_code(error)
    report = progress.failure or result
    report.update(total_s=round(time.monotonic() - progress.start, 3), cleanup_ms=progress.cleanup_ms,
                  cleanup="failed" if progress.cleanup_errors else "verified")
    if progress.cleanup_errors:
        report["cleanup_errors"] = progress.cleanup_errors
    print(json.dumps(report), flush=True)
    return 1 if progress.failure else 0


if __name__ == "__main__":
    raise SystemExit(main())
