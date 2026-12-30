#!/usr/bin/python3 -I
"""Test-only transport faults for either public client, using its own real CLI."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import ctypes
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lifecycle import CLI, LIB, Client, EngineError, Observer, count_fds, exchange, image, until


# Fixed before launch. Measure at admission, saturation and drain, excluding
# the app and the test driver. These are fixture budgets, not host OS limits.
LINE = 65_536
LIVE = 8
JOBS = 32
SUPERVISOR_FD_GROWTH = 16
SUPERVISOR_RSS_GROWTH = 64 * 1024 * 1024
BRIDGE_FDS = 24
BRIDGE_RSS = 96 * 1024 * 1024
INPUT_SECONDS = 5
OUTPUT_SECONDS = 2


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def resident(pid):
    # Darwin PROC_PIDTASKINFO, with resident size as the second uint64_t.
    info = ctypes.create_string_buffer(256)
    n = LIB.proc_pidinfo(pid, 4, ctypes.c_uint64(0), info, len(info))
    require(n >= 16, "missing task memory sample")
    return ctypes.c_uint64.from_buffer(info, 8).value


class Limits:
    def __init__(self, root, target):
        run = Observer(root, target).record()
        self.pid = run["supervisor"]["pid"]
        require(run["bundle"] == "org.appsim.fixture.counter" and run["offline"]
                and all(run[key] == value for key, value in target.items())
                and image(self.pid) == CLI, "wrong test generation")
        self.fds = count_fds(self.pid)
        self.rss = resident(self.pid)
        self.peaks = [0, 0, 0, 0]

    def sample(self, bridge):
        values = (count_fds(self.pid) - self.fds, resident(self.pid) - self.rss,
                  count_fds(bridge.pid), resident(bridge.pid))
        self.peaks = [max(a, b) for a, b in zip(self.peaks, values)]
        bounds = (SUPERVISOR_FD_GROWTH, SUPERVISOR_RSS_GROWTH, BRIDGE_FDS, BRIDGE_RSS)
        require(all(v <= bound for v, bound in zip(values, bounds)),
                f"pressure budget exceeded (supervisor delta, bridge absolute) {values}")


def send(bridge, data):
    bridge.stdin.write(data)
    bridge.stdin.flush()


def fill_queue(root, target, auth, bridge, request, limits):
    # Hold one authenticated tap after queue admission but before dispatch.
    # Its deadline expires while independent reads consume every queue slot.
    from faults import Faults

    faults = Faults()
    faults.root = root
    client = Client(CLI, auth)

    def read(peer):
        try:
            exchange(peer, 2, auth, "geometry", target, timeout_ms=20)
        except EngineError as error:
            return str(error)
        raise AssertionError("a read bypassed the paused UI worker")

    with ExitStack() as stack, ThreadPoolExecutor(max_workers=LIVE - 1) as pool:
        peers = [stack.enter_context(client.process("control")) for _ in range(LIVE - 1)]
        for peer in peers:
            exchange(peer, 2, auth, "hello", target)
        with faults.pause("queued") as reached:
            send(bridge, json.dumps(dict(request, timeout_ms=100)).encode() + b"\n")
            require(reached()["pid"] == limits.pid, "wrong worker paused")
            for i in range(0, JOBS, len(peers)):
                group = peers[:JOBS - i]
                jobs = [pool.submit(read, peer) for peer in group]
                # Observe throughout admission. Thread scheduling need not
                # place every connection in the same 20 ms sample.
                def finished():
                    limits.sample(bridge)
                    return all(job.done() for job in jobs)

                until(finished, timeout=1.5)
                require(all(job.result() == "deadline" for job in jobs), "queue filled early")
            require(read(peers[0]) == "busy", "queue admitted more than 32 pending jobs")
            limits.sample(bridge)
    until(lambda: count_fds(limits.pid) <= limits.fds, timeout=2)
    limits.sample(bridge)


def hold_live(root, target, stack, limits):
    # Only the fault observer touches an internal endpoint. The clients use
    # fresh public management requests while all live reads are incomplete.
    name = target["generation"] + ".live.sock"
    require((root / name).is_socket() and not (root / name).is_symlink(), "bad test endpoint")
    os.chdir(root)  # Relative addressing avoids the Darwin sun_path limit.
    pending = []
    for _ in range(LIVE):
        peer = stack.enter_context(socket.socket(socket.AF_UNIX))
        peer.settimeout(1)
        peer.connect(name)
        peer.sendall(b"{")
        pending.append(peer)
    until(lambda: count_fds(limits.pid) >= limits.fds + LIVE, timeout=1)
    with socket.socket(socket.AF_UNIX) as excess:
        excess.settimeout(1)
        excess.connect(name)
        with excess.makefile("rb") as stream:
            require(json.loads(stream.readline(256)) == {"error": "busy"}, "live limit missed")
    require(not select.select(pending, [], [], 0)[0], "incomplete reads already closed")


def block_output(root, target, bridge, reader, writer, line, limits):
    send(bridge, line)
    # Both ends stay open. Verify that real capture data has filled the small
    # socket before the owner checks management, without consuming any bytes.
    until(lambda: select.select([reader], [], [], 0)[0]
          and not select.select([], [writer], [], 0)[1], timeout=2)
    start = time.monotonic()
    with ExitStack() as held:
        hold_live(root, target, held, limits)
        limits.sample(bridge)
        (root / "traffic-ready-unread").touch(exist_ok=False)
        require(bridge.wait(timeout=OUTPUT_SECONDS + 1) == 4, "unread bridge did not expire")
        require(time.monotonic() - start >= OUTPUT_SECONDS - 0.5, "premature output failure")
        require(b"iVBORw0KGgo" in reader.recv(2048), "output was not a real PNG chunk")


def stall_input(root, bridge, line, limits):
    # Valid mutation except for the missing LF. Whitespace must not extend
    # the deadline and the owner must not have to close the input to recover.
    start = time.monotonic()
    send(bridge, line[:-1])
    limits.sample(bridge)
    (root / "traffic-ready-partial").touch(exist_ok=False)
    for _ in range(INPUT_SECONDS - 1):
        require(bridge.poll() is None, "partial request returned early")
        time.sleep(1)
        send(bridge, b" ")
    require(bridge.wait(timeout=1.65) == 4, "partial frame did not expire")
    require(INPUT_SECONDS - 0.5 <= time.monotonic() - start <= INPUT_SECONDS + 0.75,
            "partial read did not use an absolute five-second budget")


def interrupt(root):
    case = (root / "traffic-case").read_text()
    hello = sys.stdin.buffer.readline(LINE + 1)
    request = json.loads(hello)
    require(request["cmd"] == "hello" and hello.endswith(b"\n"), "missing public handshake")
    target = {key: request[key] for key in ("instance", "generation")}
    limits = Limits(root, target)
    reader, writer = socket.socketpair()
    with reader, writer, ExitStack() as stack:
        writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
        reader.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        reader.settimeout(6)
        output = stack.enter_context(reader.makefile("rb"))
        bridge = stack.enter_context(subprocess.Popen([CLI, "control"], stdin=subprocess.PIPE,
                                                      stdout=writer))
        try:
            # Valid at precisely 65,536 bytes, including the terminating LF.
            send(bridge, hello[:-1].ljust(LINE - 1) + b"\n")
            response = output.readline(LINE)
            require(json.loads(response)["ok"]["generation"] == target["generation"],
                    "maximum permitted frame rejected")
            limits.sample(bridge)
            sys.stdout.buffer.write(response)
            sys.stdout.buffer.flush()
            line = sys.stdin.buffer.readline(LINE + 1)
            mutation = json.loads(line)
            expected = "shot" if case == "unread" else "touch"
            require(mutation["cmd"] == expected and line.endswith(b"\n"), "wrong fault input")
            if case == "unread":
                block_output(root, target, bridge, reader, writer, line, limits)
                response = b""
            else:
                if case == "queue":
                    fill_queue(root, target, request["auth"], bridge, mutation, limits)
                    error = "outcome_unknown"
                elif case == "partial":
                    stall_input(root, bridge, line, limits)
                    error = "deadline"
                elif case in ("malformed", "oversized"):
                    # Keep the entire authenticated tap before the corrupt suffix.
                    invalid = line[:-1] + b"\xff" if case == "malformed" else line[:-1].ljust(LINE)
                    send(bridge, invalid + b"\n")
                    require(bridge.wait(timeout=2) == 2, "bad frame not rejected")
                    error = "invalid_request" if case == "malformed" else "oversize"
                else:
                    raise AssertionError("unexpected test mode")
                response = output.readline(LINE)
                reply = json.loads(response)
                require(reply.get("error") == error and "ok" not in reply, "wrong rejection")
                if case == "queue":
                    bridge.stdin.close()
                    require(bridge.wait(timeout=1) == 0, "could not drain paused bridge")
                else:
                    require(reply["id"] is None, "invalid outer frame became a command")
        finally:
            if bridge.poll() is None:
                bridge.kill()
    # A failed adapter can also lose a response. Record independent proof
    # before forwarding the actual frame or letting the caller observe EOF.
    (root / ("traffic-ok-" + case)).write_text(json.dumps(limits.peaks))
    sys.stdout.buffer.write(response)
    sys.stdout.buffer.flush()


if __name__ == "__main__":
    directory = Path(os.environ["APPSIM_RUST_ROOT"]).resolve(strict=True)
    if sys.argv[1:] == ["control"]:
        interrupt(directory)
    elif len(sys.argv) == 4 and sys.argv[1] == "gone":
        watched = Observer(directory, dict(instance=sys.argv[2], generation=sys.argv[3]))
        until(watched.gone, timeout=4)
    else:
        raise ValueError("invalid observer command")
