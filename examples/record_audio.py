"""Record one short offline run using two control bridges and a local MOV muxer."""
import argparse
import base64
import json
import math
import os
from pathlib import Path
import secrets
import struct
import subprocess
import tempfile
import time

from counter import Client, EngineError, center, exchange, node


HEADER = struct.Struct("<IBd")
START = b"\x00\x00\x00\x01"
MAX_FRAME = 16 * 1024 * 1024
MAX_VIDEO = 32 * 1024 * 1024


class Video:
    """Keep original capture times, including long pauses on static screens."""

    def __init__(self, output, duration):
        self.output, self.duration = output, duration
        self.buffer = bytearray()
        self.frames = []
        self.parameters = {}
        self.start = None

    def drain(self, pipe):
        # read1 includes bytes prefetched by the JSON handshake. One bounded
        # batch per poll gives the independent PCM channel time to catch up.
        for _ in range(16):
            data = pipe.read1(65536)
            if not data:
                break
            self.buffer.extend(data)
            while len(self.buffer) >= HEADER.size:
                size, key, stamp = HEADER.unpack_from(self.buffer)
                if (not 5 <= size <= MAX_FRAME or key not in (0, 1)
                        or not math.isfinite(stamp) or stamp <= 0):
                    raise EngineError("invalid_frame")
                if len(self.buffer) < HEADER.size + size:
                    break
                frame = self.buffer[HEADER.size:HEADER.size + size]
                del self.buffer[:HEADER.size + size]
                self.append(frame, key, stamp)

    def append(self, frame, key, stamp):
        if self.start is None:
            if not key:
                raise EngineError("missing_keyframe")
            self.start = stamp
        seconds = stamp - self.start
        if seconds >= self.duration:
            return
        if self.frames and seconds <= self.frames[-1]["seconds"]:
            raise EngineError("invalid_video_clock")
        if not frame.startswith(START) or len(self.frames) >= 512:
            raise EngineError("invalid_video")
        offset = self.output.tell()
        picture = False
        for part in frame.split(START, 1025)[1:]:
            if not part or START in part:
                raise EngineError("invalid_unit")
            kind = part[0] & 31
            if kind in (7, 8):
                # A changed SPS/PPS requires a new track, e.g. on rotation.
                if len(part) > 65535 or self.parameters.setdefault(kind, part) != part:
                    raise EngineError("format_changed")
                continue
            if kind in (1, 5):
                picture = True
                if (kind == 5) != bool(key):
                    raise EngineError("invalid_keyframe")
            self.output.write(struct.pack(">I", len(part)))
            self.output.write(part)
        if not picture or len(self.parameters) != 2 or self.output.tell() > MAX_VIDEO:
            raise EngineError("invalid_video")
        self.frames.append(dict(seconds=seconds, key=bool(key), size=self.output.tell() - offset))


class Audio:
    """Place one stream on the video clock. Keep real gaps as silence."""

    def __init__(self, start, duration, after):
        self.start, self.duration, self.after = start, duration, after
        self.stream = self.rate = self.end = None
        self.data = bytearray()
        self.count = 0

    def poll(self, call):
        for _ in range(8):
            page = call("audio_samples", {"after": self.after, "limit": 16})
            if page["lost"] or page["after"] != self.after or len(page["packets"]) > 16:
                raise EngineError("audio_overrun")
            for packet in page["packets"]:
                self.append(packet)
            if page["next"] != self.after:
                raise EngineError("invalid_cursor")
            if not page["more"]:
                return
        raise EngineError("audio_backlog")

    def append(self, packet):
        rate, stream = packet["sample_rate"], packet["stream"]
        frames, stamp = packet["frames"], packet["captured_seconds"]
        if (packet["id"] != self.after + 1 or rate not in (44100, 48000)
                or stream <= 0 or not 1 <= frames <= 1024 or not math.isfinite(stamp)
                or len(packet["pcm"]) > 2732 or self.count >= 2048):
            raise EngineError("invalid_packet")
        self.after += 1
        self.count += 1
        pcm = base64.b64decode(packet["pcm"], validate=True)
        if len(pcm) != frames * 2:
            raise EngineError("invalid_pcm")
        position = round((stamp - self.start) * rate)
        total = self.duration * rate
        if position + frames <= 0 or position >= total:
            return
        if self.stream is None:
            self.stream, self.rate = stream, rate
            self.data = bytearray(total * 2)
        if stream != self.stream or rate != self.rate:
            raise EngineError("multiple_audio_formats_or_streams")
        # Manual rendering may be paced by a timer. Suppress small delivery
        # jitter without collapsing real pauses or concatenating fast exports.
        if self.end is not None:
            if abs(position - self.end) <= min(frames // 2, rate // 100):
                position = self.end
            elif position < self.end:
                raise EngineError("overlapping_audio")
        self.end = position + frames
        left, right = max(0, position), min(total, self.end)
        if left < right:
            self.data[left * 2:right * 2] = pcm[(left - position) * 2:(right - position) * 2]


def tap(client, call, identifier):
    tree = call("tree")
    button = node(tree, identifier)
    if any(button.get(key) for key in ("covered", "disabled", "offscreen")):
        raise EngineError("unavailable_target")
    x, y = center(button)
    result = call("touch", dict(x=x, y=y, revision=tree["geometry"]["revision"]), client.reserve())
    if result.get("dispatched") is not True:
        raise EngineError("outcome_unknown")


def capture(client, target, call, directory, duration, tap_id):
    initial = call("audio_output")
    if (initial["source"], initial["encoding"], initial["channels"]) != ("av_audio_engine", "pcm_s16le", 1):
        raise EngineError("unsupported_audio")
    with client.process("control") as bridge, (directory / "video.avcc").open("xb") as output:
        try:
            exchange(bridge, 2, client.auth, "hello", target)
            info = exchange(bridge, 2, client.auth, "stream", target, {"fps": 24})
            if info["codec"] != "h264" or info["format"] != "annexb":
                raise EngineError("unsupported_video")
            video = Video(output, duration)
            os.set_blocking(bridge.stdout.fileno(), False)
            deadline = time.monotonic() + 5
            while not video.frames:
                video.drain(bridge.stdout)
                if bridge.poll() is not None or time.monotonic() >= deadline:
                    raise EngineError("no_video")
                time.sleep(.005)
            audio = Audio(video.start, duration, initial["latest"])
            # Both agent timestamps use the host monotonic clock. Allow the
            # last asynchronous mixer callback a short window to arrive.
            end = time.monotonic() + duration + .25
            if tap_id:
                tap(client, call, tap_id)
            while time.monotonic() < end:
                video.drain(bridge.stdout)
                if bridge.poll() is not None:
                    raise EngineError("video_disconnected")
                audio.poll(call)
                time.sleep(.025)
            video.drain(bridge.stdout)
            audio.poll(call)
            if call("audio_output")["dropped"] != initial["dropped"]:
                raise EngineError("audio_dropped")
        finally:
            # Only the dedicated video bridge changes framing. Closing it
            # leaves the ordinary control session and target available.
            bridge.stdout.close()
            if bridge.poll() is None:
                bridge.terminate()
    if not audio.data or not any(audio.data):
        raise EngineError("no_nonzero_audio")
    (directory / "audio.pcm").write_bytes(audio.data)
    metadata = dict(duration=duration, sampleRate=audio.rate, frames=video.frames,
                    sps=base64.b64encode(video.parameters[7]).decode("ascii"),
                    pps=base64.b64encode(video.parameters[8]).decode("ascii"))
    (directory / "capture.json").write_text(json.dumps(metadata))


def record(cli, app, movie, duration=4, tap_id=None):
    movie = Path(movie).absolute()
    if type(duration) is not int or not 1 <= duration <= 8:
        raise ValueError("duration must be 1–8 whole seconds")
    if movie.suffix.lower() != ".mov" or os.path.lexists(movie):
        raise ValueError("choose an unused .mov path")
    client = Client(cli)
    path = str(Path(app).resolve())
    inspection = client.manage("inspect", args={"path": path})
    with tempfile.TemporaryDirectory(prefix=".appsim-record-", dir=movie.parent) as temp:
        directory = Path(temp)
        target = client.manage("launch", args=dict(path=path, build=inspection["build"],
                               name="record-" + secrets.token_hex(4), offline=True, capture_audio=True),
                               ticket=client.reserve())
        try:
            client.wait(target, lambda status: status["health"] == "interactive", limit=120)
            client.manage("renew", target, ticket=client.reserve())
            with client.process("control") as control:
                def call(cmd, args=None, ticket=""):
                    return exchange(control, 2, client.auth, cmd, target, args, ticket)

                hello = call("hello")
                if (hello.get("capture_audio") is not True or hello.get("offline") is not True
                        or hello.get("can_drive") is not True or hello["build"] != inspection["build"]
                        or hello["fidelity"].get("audio_output") != "partial"
                        or not {"stream", "audio_output", "audio_samples"}.issubset(hello["commands"])):
                    raise EngineError("unsupported_capture")
                capture(client, target, call, directory, duration, tap_id)
        finally:
            client.close(target)

        # No instance remains live while the local muxer starts up.
        muxer = Path(__file__).with_suffix(".swift")
        result = subprocess.run(["xcrun", "swift", "-suppress-warnings", str(muxer), temp],
                                check=True, text=True, stdout=subprocess.PIPE, timeout=90)
        report = json.loads(result.stdout)
        generated = directory / "recording.mov"
        generated.chmod(0o600)
        os.link(generated, movie)  # Atomic publication without replacing an existing file.
        return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli")
    parser.add_argument("app")
    parser.add_argument("movie")
    parser.add_argument("--duration", type=int, default=4, choices=range(1, 9))
    parser.add_argument("--tap-id", help="tap this accessibility identifier after the first frame")
    print(json.dumps(record(**vars(parser.parse_args())), indent=2))
