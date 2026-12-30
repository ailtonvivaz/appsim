"""Measure a single continuous 3x stream alongside independent UI control."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time

from lifecycle import CLI, ROOT, Client, Run, center, exchange, node, snapshot, until
from counter import EngineError, initial_tree
from soak import identity
from study import observe, times


clock = time.monotonic
FRAME = struct.Struct("<IBd")
REPORT_SECONDS = 300


def require(condition, reason):
    if not condition:
        raise AssertionError(reason)


def cause(error):
    # Exception messages can include paths, target handles or a complete
    # status response. Only report known protocol codes from the engine.
    if isinstance(error, EngineError) and str(error) in {
        "stale_geometry", "outside_surface", "no_surface", "no_focus", "unsupported",
        "busy", "disconnected", "deadline", "outcome_unknown", "stale_generation",
        "expired", "denied", "canceled", "not_ready", "not_running", "ui_stalled",
        "storage_failed", "io_failed", "invalid_request", "invalid_agent_response",
    }:
        return str(error)
    if isinstance(error, AssertionError) and str(error) in {
        "rotation dispatch failed", "unstable rotated surface", "invalid state after rotation",
        "unordered interaction", "unexpected counter effect", "incorrect unchanged response",
        "conditional and full reads differ", "process or generation changed",
        "owner lease did not advance", "incorrect decoded extent", "stream ended before stop",
        "premature EOF or incomplete frame header", "incomplete Annex B frame",
    }:
        return str(error)
    return type(error).__name__


def surface(tree):
    geometry = tree.get("geometry", {})
    result = {key: geometry.get(key) for key in ("width", "height", "revision")
              if type(geometry.get(key)) in (int, float) and math.isfinite(geometry[key])}
    orientation = geometry.get("orientation")
    if orientation in ("portrait", "landscape", "portrait_upside_down", "landscape_left", "landscape_right"):
        result["orientation"] = orientation
    elif "width" in result and "height" in result:
        result["orientation"] = "landscape" if result["width"] > result["height"] else "portrait"
    try:
        label = node(tree, "count")["label"]
        if isinstance(label, str) and label.isascii() and label.isdecimal() and len(label) <= 10:
            result["counter"] = int(label)
    except (KeyError, StopIteration, TypeError):
        pass
    return result


def producer_status(reader):
    status = reader.call("stream_status")
    state = status.get("state")
    require(state in ("idle", "running", "reader_closed", "setup_failed", "no_frames",
                      "encode_failed", "encode_timeout", "invalid_frame", "write_failed"),
            "unknown producer state")
    keys = ("subscription", "frames", "keyframes", "capture_misses", "dropped", "timeouts", "restarts")
    require(all(type(status[key]) is int and 0 <= status[key] < 2**64 for key in keys),
            "invalid producer count")
    return dict(state=state, **{key: status[key] for key in keys})


class Diagnostics:
    """Observe the last request without retrying it or changing the study's tree."""

    def __init__(self, owner, reader, media):
        self.owner, self.reader, self.media = owner, reader, media
        self.start = clock()
        self.tree = {}
        self.actions = self.expected = 0
        self.phase = "initial"
        self.command = self.ticket = self.bridge = None

    def reserve(self, peer, command, **intent):
        self.phase = self.command = command
        self.peer, self.intent, self.ticket = peer, intent, None
        self.ticket = peer.client.reserve()
        return self.ticket

    def operation(self):
        operation = dict(command=self.command, **self.intent)
        if self.ticket is None:
            return dict(operation, state="unsubmitted")
        receipt = self.peer.client.manage("operation", ticket=self.ticket)
        state = receipt.get("state")
        operation["state"] = state if state in (
            "reserved", "queued", "dispatching", "complete", "rejected", "canceled", "unknown"
        ) else "unrecognized"
        if state != "reserved":
            operation["same_target"] = all(receipt.get(k) == v for k, v in self.peer.target.items())
        result = receipt.get("result") or {}
        if "error" in result:
            operation["cause"] = cause(EngineError(result["error"]))
        dispatched = (result.get("value") or {}).get("dispatched")
        if isinstance(dispatched, bool):
            operation["dispatched"] = dispatched
        return operation

    def report(self, error=None):
        sampled = clock()
        report = dict(event="error" if error is not None else "progress",
                      elapsed_s=round(sampled - self.start, 3), frames=self.media.frames,
                      actions=self.actions, expected=self.expected, phase=self.phase,
                      decoded_pixels=self.media.decoded_pixels)
        try:
            report["last_surface"] = surface(self.tree)
        except Exception as failure:
            report["surface_error"] = cause(failure)
        if error is not None:
            report["cause"] = cause(error)
            # Sample the counter first, while the stream is still open. A
            # fresh observer needs no synchronization with a failed driver.
            try:
                with self.reader.client.process("control") as proc:
                    exchange(proc, 2, self.reader.client.auth, "hello", self.reader.target)
                    fresh = exchange(proc, 2, self.reader.client.auth, "tree", self.reader.target)
                    report["after_error"] = surface(fresh)
                    report["read_delay_ms"] = round((clock() - sampled) * 1000)
            except Exception as failure:
                report["read_error"] = cause(failure)
        try:
            health = self.owner.manage("status")["health"]
            if health in ("unavailable", "channel_ready", "no_surface", "interactive",
                          "stalled", "disconnected", "unknown"):
                report["health"] = health
        except Exception as failure:
            report["status_error"] = cause(failure)
        if self.bridge:
            report["bridge_exit"] = self.bridge.poll()
            try:
                report["producer"] = producer_status(self.reader)
            except Exception as failure:
                report["producer_error"] = cause(failure)
        if self.command:
            try:
                report["operation"] = self.operation()
            except Exception as failure:
                report["operation"] = dict(command=self.command, lookup_error=cause(failure))
        try:
            print(json.dumps(report, separators=(",", ":")), file=sys.stderr, flush=True)
        except (OSError, ValueError):
            pass  # A closed diagnostic pipe must not mask the study failure.


class Stream:
    def __init__(self):
        self.frames = self.payload_bytes = 0
        self.decoded_pixels = None
        self.key = (0, None)
        self.gaps = []
        self.stopping = threading.Event()

    def drain(self, pipe):
        # Static screens may be completely idle. Only stop can authorize EOF.
        last = stamp = 0
        while True:
            raw = pipe.read(FRAME.size)
            if not raw and self.stopping.is_set():
                return
            require(len(raw) == FRAME.size, "premature EOF or incomplete frame header")
            size, key, captured = FRAME.unpack(raw)
            require(5 <= size <= 16 * 1024**2 and key in (0, 1), "bad frame envelope")
            require(math.isfinite(captured) and captured > stamp, "invalid capture clock")
            data = pipe.read(size)
            require(len(data) == size and data.startswith(b"\x00\x00\x00\x01"), "incomplete Annex B frame")
            now = clock()
            if last:
                self.gaps.append(now - last)
            else:
                require(key, "stream did not start with a keyframe")
                self.first_frame = now
            last, stamp = now, captured
            self.frames += 1
            self.payload_bytes += size
            if key:
                # Keep at most the latest keyframe for the independent decoder.
                self.key = (self.key[0] + 1, data)

    def decode(self, previous, points):
        expected = [int(side * 3) & ~1 for side in points]
        # Decode in memory without blocking the frame consumer. ffprobe emits
        # only frame metadata, even for a full-resolution device surface.
        deadline = clock() + 8
        while True:
            until(lambda: self.key[0] > previous, timeout=deadline - clock())
            index, data = self.key
            result = subprocess.run([
                "ffprobe", "-v", "error", "-f", "h264", "-show_frames",
                "-show_entries", "frame=key_frame,width,height", "-of", "json", "pipe:0",
            ], input=data, capture_output=True, timeout=6, check=True)
            frame, = json.loads(result.stdout)["frames"]
            require(not result.stderr and frame["key_frame"] == 1, "incorrect decoded keyframe")
            if [frame["width"], frame["height"]] == expected:
                self.decoded_pixels = expected
                return expected
            # A previous-size keyframe can already be in flight during rotation.
            require(previous and clock() < deadline, "incorrect decoded extent")
            previous = index


def points(tree):
    return [tree["geometry"][name] for name in ("width", "height")]


def exercise(owner, driver, reader, media, consumer, tree, options, diagnostics):
    original = identity(owner)
    expiry = owner.manage("status")["expires_ms"]
    renewals, actions, samples, rotations = [], [], [], []
    expected = unchanged = changed = 0
    diagnostics.phase = "decode"
    decoded = [media.decode(0, points(tree))]
    start = diagnostics.start = clock()
    end = start + options.seconds
    next_report = start + REPORT_SECONDS
    turns = [(start + options.seconds / 3, "landscape"),
             (start + 2 * options.seconds / 3, "portrait")] if options.rotate else []
    next_action = next_sample = next_renewal = start
    while True:
        if consumer.done():
            diagnostics.phase = "stream"
            consumer.result()
            raise AssertionError("stream ended before stop")
        now = clock()
        if now >= next_report:
            diagnostics.report()
            next_report += REPORT_SECONDS
            now = clock()
        if now >= next_renewal:
            renewed = owner.manage("renew", ticket=diagnostics.reserve(owner, "renew"))
            require(renewed["expires_ms"] > expiry, "owner lease did not advance")
            expiry = renewed["expires_ms"]
            renewals.append(clock() - now)
            next_renewal = now + 8
        if now >= next_sample or now >= end:
            diagnostics.phase = "sample"
            require(identity(owner) == original, "process or generation changed")
            samples.append(observe([owner]))
            next_sample = now + min(10, options.seconds / 3)
        if turns and now >= turns[0][0]:
            _, orientation = turns.pop(0)
            began, previous = clock(), media.key[0]
            ticket = diagnostics.reserve(driver, "rotate", orientation=orientation)
            receipt = driver.call("rotate", {"orientation": orientation}, ticket)
            require(receipt["dispatched"], "rotation dispatch failed")
            diagnostics.phase = "rotation_read"
            dimensions = points(tree)[::-1]
            until(lambda: points(reader.call("geometry")) == dimensions)
            require(reader.call("settle", {"quiet_ms": 100})["stable"], "unstable rotated surface")
            fresh = reader.call("tree")
            require(points(fresh) == dimensions and fresh["geometry"]["revision"] > tree["geometry"]["revision"]
                    and node(fresh, "count")["label"] == str(expected), "invalid state after rotation")
            tree = diagnostics.tree = fresh
            diagnostics.phase = "decode"
            decoded.append(media.decode(previous, dimensions))
            rotations.append(clock() - began)
            continue
        if now >= next_action or now >= end:
            # End with a visible edit so a live but frozen stream cannot pass.
            positive = now >= end or len(actions) % 2 == 0
            control = "increment" if positive else "inert"
            x, y = center(node(tree, control))
            args = dict(x=x, y=y, revision=tree["geometry"]["revision"])
            began, frames = clock(), media.frames
            ticket = diagnostics.reserve(driver, "touch", expected_if_dispatched=expected + int(positive))
            receipt = driver.call("touch", args, ticket)
            diagnostics.phase = "touch_read"
            conditional = reader.call("tree", {"since": tree["revision"]})
            full = reader.call("tree")
            actions.append(clock() - began)
            expected += int(positive)
            diagnostics.actions, diagnostics.expected = len(actions), expected
            require(receipt["dispatched"] and tree["sequence"] < receipt["sequence"]
                    < conditional["sequence"] < full["sequence"], "unordered interaction")
            require(not full["partial"] and full["geometry"] == tree["geometry"] and
                    node(full, "count")["label"] == str(expected), "unexpected counter effect")
            if conditional.get("unchanged"):
                require(conditional["revision"] == tree["revision"] and
                        snapshot(tree) == snapshot(full), "incorrect unchanged response")
                unchanged += 1
            else:
                require(snapshot(conditional) == snapshot(full), "conditional and full reads differ")
            changed += int(full["revision"] != tree["revision"])
            tree = diagnostics.tree = full
            if now >= end:
                until(lambda: media.frames > frames)
                break
            next_action = now + options.interval
        wake = min(next_action, next_renewal, next_sample, next_report, end, turns[0][0] if turns else end)
        time.sleep(max(0, wake - clock()))
    require(not turns and not consumer.done() and changed >= expected, "incomplete study")
    return dict(duration_s=round(clock() - start, 3), decoded_pixels=decoded,
                action_latency=times(actions), renewal_latency=times(renewals),
                rotation_latency=times(rotations) if rotations else None,
                increments=expected, inert=len(actions) - expected,
                action_reads=dict(full=2 * len(actions) - unchanged, unchanged=unchanged,
                                  revision_changes=changed),
                resources=dict(samples=len(samples), start=samples[0], end=samples[-1],
                               peak={k: max(s[k] for s in samples) for k in samples[0]}))


def stream(owner, driver, reader, options):
    media = Stream()
    diagnostics = Diagnostics(owner, reader, media)
    try:
        tree = diagnostics.tree = initial_tree(reader.call)
        require(node(tree, "count")["label"] == "0" and not tree["partial"], "bad initial tree")
        require(driver.call("hello")["generation"] == owner.target["generation"], "wrong driver target")
        before = observe([owner])
    except BaseException as error:
        diagnostics.report(error)
        raise
    diagnostics.phase = "stream"
    with reader.client.process("control") as proc, ThreadPoolExecutor(max_workers=1) as pool:
        if "stream_status" in reader.call("hello")["commands"]:
            diagnostics.bridge = proc
        timer = threading.Timer(options.seconds + 45, proc.kill)
        timer.start()
        try:
            start = clock()
            exchange(proc, 2, reader.client.auth, "hello", reader.target)
            header = exchange(proc, 2, reader.client.auth, "stream", reader.target,
                              {"scale": 3, "fps": options.fps})
            require(header["codec"] == "h264" and header["format"] == "annexb" and
                    header["scale"] == 3 and header["fps"] == options.fps and
                    header["points"] == points(tree), "stream header mismatch")
            consumer = pool.submit(media.drain, proc.stdout)
            until(lambda: media.frames > 0)
            first_ms = round((media.first_frame - start) * 1000)
            result = exercise(owner, driver, reader, media, consumer, tree, options, diagnostics)
            require(header["pixels"] == result["decoded_pixels"][0], "wrong initial extent")
            if diagnostics.bridge:
                result["producer"] = producer_status(reader)
                require(result["producer"]["state"] == "running" and
                        result["producer"]["subscription"] == 1, "producer ended or restarted")
            diagnostics.phase = "stop"
            start = clock()
            media.stopping.set()
            owner.manage("stop")
            owner.client.wait(owner.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
            consumer.result(timeout=6)
            require(proc.wait(timeout=5) == 0, "video bridge failed")
            return dict(result, before_stream=before, requested_fps=options.fps, scale=header["scale"],
                        requested_seconds=options.seconds, interval_s=options.interval,
                        first_frame_ms=first_ms, stop_and_eof_ms=round((clock() - start) * 1000),
                        frames=media.frames, keyframes=media.key[0], payload_bytes=media.payload_bytes,
                        arrival_gap=times(media.gaps))
        except BaseException as error:
            diagnostics.report(error)
            raise
        finally:
            timer.cancel()
            if proc.poll() is None:
                proc.kill()


def study(root, options):
    os.environ["APPSIM_RUST_ROOT"] = str(root)
    client = Client(CLI)
    path = str(ROOT / "build/fixtures/swift-uikit/Counter.app")
    build = client.manage("inspect", args={"path": path})["build"]
    args = dict(path=path, build=build, name="media", offline=True)
    owner = Run(client, client.manage("launch", args=args, ticket=client.reserve()), root)
    with ExitStack() as cleanup:
        cleanup.callback(owner.cleanup)
        owner.ready()

        def connection(role):
            auth = owner.manage("grant", args={"role": role})["auth"]
            peer = Run(Client(CLI, auth), owner.target, root)
            cleanup.callback(peer.disconnect)
            return peer

        driver, reader = connection("driver"), connection("observer")
        result = stream(owner, driver, reader, options)
    require(not client.manage("list") and owner.observer.gone() and not any(
        any(root.glob(pattern)) for pattern in ("instances/*", "trash/*", "*.sock", "*.peer")),
        "residual runtime resources")
    require(client.manage("inspect", args={"path": path})["build"] == build, "source changed")
    print(json.dumps(dict(result, cleanup="verified", fixture=build)), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=120)
    parser.add_argument("--interval", type=float, default=0.5, help="seconds between control attempts")
    parser.add_argument("--fps", type=int, default=30, help="requested capture rate, never a minimum")
    parser.add_argument("--rotate", action="store_true", help="rotate out and back on the same stream")
    options = parser.parse_args()
    if not 5 <= options.seconds <= 3600 or not 0.05 <= options.interval <= 30 or not 1 <= options.fps <= 60:
        parser.error("use 5–3600 seconds, a 0.05–30 second interval and 1–60 requested fps")
    if not shutil.which("ffprobe"):
        parser.error("ffprobe is required to verify decoded keyframes")
    with tempfile.TemporaryDirectory(prefix="appsim-media-", dir=ROOT / "build") as directory:
        study(Path(directory), options)
