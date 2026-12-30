"""Standalone counter client. Requires only Python's standard library and the packaged CLI."""
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import struct
import subprocess
import sys
import time
import zlib


class EngineError(RuntimeError):
    pass


def exchange(proc, version, auth, cmd, target=None, args=None, ticket="", timeout_ms=5000):
    request = dict(v=version, id=secrets.token_hex(8), cmd=cmd,
                   auth=auth, args=args or {}, ticket=ticket, timeout_ms=timeout_ms, **(target or {}))
    proc.stdin.write(json.dumps(request).encode() + b"\n")
    proc.stdin.flush()
    chunks = []
    while True:
        line = proc.stdout.readline(4 * 1024 * 1024 + 1024)
        if not line.endswith(b"\n"):
            raise EngineError("disconnected")
        reply = json.loads(line)
        if reply.get("id") != request["id"] or reply.get("v") != version:
            raise EngineError("wrong_reply")
        if any(reply.get(key) != request[key] for key in ("instance","generation","ticket") if request.get(key)):
            raise EngineError("wrong_binding")
        if sum(k in reply for k in ("chunk","error","ok")) != 1:
            raise EngineError("ambiguous_reply")
        if "error" in reply:
            raise EngineError(reply["error"])
        if "chunk" in reply:
            if (cmd != "shot" or reply["index"] != len(chunks) or len(chunks) >= 342
                    or not isinstance(reply["chunk"],str) or not 0 < len(reply["chunk"]) <= 65536):
                raise EngineError("invalid_transfer")
            chunks.append(reply["chunk"])
            continue
        result = reply["ok"]
        if cmd == "shot":
            data = base64.b64decode("".join(chunks), validate=True)
            if (len(data) > 16*1024*1024 or len(data) != result["length"]
                    or hashlib.sha256(data).hexdigest() != result["sha256"]):
                raise EngineError("capture_integrity")
            result["data"] = data
        return result


class Client:
    def __init__(self, executable, auth=None):
        self.executable = str(Path(executable).resolve())
        self.auth = auth or secrets.token_hex(32)

    def process(self, mode):
        return subprocess.Popen([self.executable, mode], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def manage(self, cmd, target=None, args=None, ticket=""):
        with self.process("request") as proc:
            return exchange(proc, 1, self.auth, cmd, target, args, ticket)

    def reserve(self):
        return self.manage("reserve")["ticket"]

    def wait(self, target, predicate, limit=15):
        deadline = time.monotonic() + limit
        renew = time.monotonic() + 10
        while True:
            status = self.manage("status", target)
            if predicate(status):
                return status
            if status["stage"] == "exited" or time.monotonic() >= deadline:
                raise EngineError(f"unexpected lifecycle state: {status}")
            if time.monotonic() >= renew:
                self.manage("renew", target, ticket=self.reserve())
                renew = time.monotonic() + 10
            time.sleep(0.05)

    def close(self, target):
        self.manage("stop", target)
        deadline = time.monotonic() + 15
        status = self.wait(target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        # The terminal write can precede release of the supervisor's lock.
        # Wait for independent confirmation before reserving a disposal.
        while time.monotonic() < deadline:
            try:
                current = self.manage("reconcile", target)
            except EngineError as error:
                if str(error) != "busy":
                    raise
            else:
                if current.get("held", False) is False:
                    if (current.get("stage") != "exited" or current.get("cleanup") != "complete"
                            or current.get("storage") != "retained"):
                        raise EngineError("cleanup_pending")
                    break
            time.sleep(0.05)
        else:
            raise EngineError("cleanup_pending")
        grant = self.manage("grant", target, {"role": "dispose"})["auth"]
        disposer = Client(self.executable, grant)
        disposer.manage("dispose", target, ticket=disposer.reserve())
        for _ in range(2):
            current = self.manage("reconcile", target)
            if (current.get("held", False) is not False or current.get("stage") != "exited"
                    or current.get("cleanup") != "complete" or current.get("storage") != "disposed"):
                raise EngineError("cleanup_pending")
        return status


def pixel(png, x, y):
    """Decode an 8-bit RGB/RGBA PNG up to the sample pixel, including PNG row filters."""
    if png[:8] != b"\x89PNG\r\n\x1a\n":
        raise EngineError("invalid_png")
    width, height, depth, kind, _, _, interlace = struct.unpack(">IIBBBBB", png[16:29])
    if not (0 <= x < width <= 8192 and 0 <= y < height <= 8192
            and kind in (2, 6) and depth == 8 and interlace == 0):
        raise EngineError("unsupported_image")
    cursor = 8
    compressed = bytearray()
    while cursor + 12 <= len(png):
        n, name = struct.unpack(">I4s", png[cursor:cursor+8])
        if name == b"IDAT":
            compressed.extend(png[cursor+8:cursor+8+n])
        cursor += n + 12
    channels = 3 if kind == 2 else 4
    stride = width * channels + 1
    rows = zlib.decompressobj().decompress(compressed, stride * (y + 1))
    previous = bytearray(stride - 1)
    for line in range(y + 1):
        start = line * stride
        method = rows[start]
        current = bytearray(rows[start+1:start+stride])
        for i in range((x + 1) * channels):
            left = current[i-channels] if i >= channels else 0
            up = previous[i]
            corner = previous[i-channels] if i >= channels else 0
            if method == 4:
                estimate = left + up - corner
                predict = min((left, up, corner), key=lambda p: abs(p-estimate))
            else:
                predict = (0, left, up, (left + up)//2)[method]
            current[i] = (current[i] + predict) & 255
        previous = current
    return tuple(previous[x*channels:x*channels+3])


def node(tree, identifier):
    return next(n for n in tree["nodes"] if n.get("id") == identifier)


def center(item):
    x, y, width, height = item["frame"]
    return x + width/2, y + height/2


def initial_tree(call):
    """A responsive surface may still be loading its application content."""
    end = time.monotonic() + 8
    while True:
        tree = call("tree")
        ids = {n.get("id") for n in tree["nodes"]}
        if {"marker","count","increment"}.issubset(ids):
            return tree
        if time.monotonic() >= end:
            raise EngineError("counter_not_ready")
        time.sleep(0.05)


def observe_marker(call, tree, expected):
    """Accessibility can update before the compositor. Poll only observations."""
    end = time.monotonic() + 3
    while True:
        if node(tree, "count")["label"] != expected:
            raise EngineError("unexpected_counter")
        x, y = center(node(tree, "marker"))
        image = call("shot")
        red, green, blue = pixel(image["data"], int(x), int(y))
        dominant, other = (red, green) if expected == "0" else (green, red)
        if dominant > max(other, blue) + 40:
            fresh = call("tree")
            if node(fresh, "count")["label"] != expected:
                raise EngineError("counter_changed_during_capture")
            if tree["geometry"]["revision"] == image["geometry"]["revision"] == fresh["geometry"]["revision"]:
                return fresh, (red,green,blue)
        if time.monotonic() >= end:
            raise EngineError("marker_did_not_converge")
        time.sleep(0.05)
        tree = call("tree")


def wait_for_renewal(client, target, original):
    until = time.monotonic() + 40
    renew = time.monotonic() + 8
    while time.monotonic() < until:
        status = client.manage("status", target)
        if status["stage"] == "exited":
            raise EngineError("lease_expired_during_renewal")
        if (status["health"] == "interactive" and status["expires_ms"] > original
                and (status.get("last_probe_ms") or 0) > original):
            print("Observed a responsive UI past the original lease")
            return
        if time.monotonic() >= renew:
            client.manage("renew", target, ticket=client.reserve())
            renew = time.monotonic() + 8
        time.sleep(.25)
    raise EngineError("renewal_not_observed")


def check(executable, app):
    client = Client(executable)
    path = str(Path(app).resolve())
    inspection = client.manage("inspect", args={"path": path})
    if inspection["architecture"] != "arm64" or inspection["platform"] != "ios-simulator":
        raise EngineError("unsupported_build")
    ticket = client.reserve()
    target = client.manage("launch", args=dict(path=path, build=inspection["build"],
                           name="proof-" + secrets.token_hex(4)), ticket=ticket)
    try:
        original = client.manage("status", target)["expires_ms"]
        client.wait(target, lambda s: s["health"] == "interactive", limit=120)
        client.manage("renew",target,ticket=client.reserve())
        if os.environ.get("APPSIM_VERIFY_LEASE") == "1":
            wait_for_renewal(client, target, original)
        with client.process("control") as proc:
            def call(cmd, args=None, ticket=""):
                return exchange(proc, 2, client.auth, cmd, target, args, ticket)

            hello = call("hello")
            if (hello["generation"] != target["generation"] or hello["instance"] != target["instance"]
                    or hello["build"] != inspection["build"] or hello["protocol"] != 2
                    or not {"tree", "touch", "shot"}.issubset(hello["commands"])):
                raise EngineError("incompatible")
            before, _ = observe_marker(call, initial_tree(call), "0")
            button = node(before, "increment")
            if any(button.get(k) for k in ["covered", "disabled", "offscreen"]):
                raise EngineError("unavailable_button")
            x, y = center(button)
            tap = client.reserve()
            receipt = call("touch", dict(x=x, y=y, revision=before["geometry"]["revision"]), tap)
            if receipt.get("dispatched") is not True:
                raise EngineError("outcome_unknown")
            end = time.monotonic() + 3
            while True:
                after = call("tree")
                if node(after, "count")["label"] == "1":
                    break
                if time.monotonic() >= end:
                    raise EngineError("effect_missing")
                time.sleep(0.05)
            _, (red, green, blue) = observe_marker(call,after,"1")
            print(f"{app} counter 0 -> 1, marker RGB {red} {green} {blue}")
    finally:
        status = client.close(target)
        if status["storage"] != "retained" or status.get("confirmed_ms") is None:
            raise EngineError("unconfirmed_retention")
        print(f"exit {status['exit']}, cleanup {status['cleanup']}, disposed")
    if client.manage("inspect", args={"path": path}) != inspection:
        raise EngineError("source_changed")


if __name__ == "__main__":
    for build in sys.argv[2:]:
        check(sys.argv[1], build)
