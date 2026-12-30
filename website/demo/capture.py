"""Verify the offline Hike example and record its two app-only frames."""
from pathlib import Path
import json
import os
import struct
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "examples"))
from counter import Client, EngineError, center, exchange, node, pixel


def observe(call, label, color):
    """Require an available button and two identical frames after the UI changes."""
    last = None
    end = time.monotonic() + 12
    while time.monotonic() < end:
        tree = call("tree")
        button = next((item for item in tree["nodes"] if item.get("id") == "save-hike"), None)
        if (button and button["label"] == label and not tree["partial"]
                and not any(button.get(key) for key in ("covered", "disabled", "offscreen"))):
            shot = call("shot", {"scale": 2})
            current = shot["data"]
            fresh = call("tree")
            if (current == last
                    and not fresh["partial"] and tree["revision"] == fresh["revision"]
                    and tree["geometry"]["revision"] == shot["geometry"]["revision"]
                    == fresh["geometry"]["revision"]):
                x, y, _, h = button["frame"]
                if pixel(current, round(2 * (x + 16)), round(2 * y + h)) == color:
                    return fresh, current
            last = current
        time.sleep(0.1)
    raise EngineError("No stable, verified frame for " + label)


def record(client, app):
    info = client.manage("inspect", args={"path": str(app)})
    target = client.manage("launch", args=dict(path=str(app), build=info["build"],
                           name="hike", offline=True), ticket=client.reserve())
    try:
        client.wait(target, lambda s: s["health"] == "interactive", limit=120)
        client.manage("renew", target, ticket=client.reserve())
        renew_at = time.monotonic() + 8
        with client.process("control") as proc:
            def call(cmd, args=None, ticket=""):
                nonlocal renew_at
                if time.monotonic() >= renew_at:
                    client.manage("renew", target, ticket=client.reserve())
                    renew_at = time.monotonic() + 8
                return exchange(proc, 2, client.auth, cmd, target, args, ticket)

            def tap(tree):
                x, y = center(node(tree, "save-hike"))
                args = dict(x=x, y=y, revision=tree["geometry"]["revision"])
                if call("touch", args, client.reserve()).get("dispatched") is not True:
                    raise EngineError("Touch not confirmed")

            hello = call("hello")
            if (hello["build"] != info["build"] or hello["protocol"] != 2
                    or hello.get("offline") is not True or hello.get("loopback_port") is not None
                    or not {"tree", "touch", "shot"}.issubset(hello["commands"])
                    or any(hello[k] != target[k] for k in ("generation", "instance"))):
                raise EngineError("Incompatible app")
            ink = (20, 46, 49)
            start, before = observe(call, "Save hike", ink)
            tap(start)
            end, after = observe(call, "Hike saved", (22, 116, 89))
            tap(end)
            restored, _ = observe(call, "Save hike", ink)
            frame = node(start, "save-hike")["frame"]
            if any(node(tree, "save-hike")["frame"] != frame for tree in (end, restored)):
                raise EngineError("Replay did not return to the original state")
            width, height = struct.unpack(">II", before[16:24])
            if (width, height) != (804, 1748) or before[16:24] != after[16:24]:
                raise EngineError(f"Unexpected capture size {width}x{height}")
            return before, after, dict(width=width // 2, height=height // 2, button=frame)
    finally:
        client.close(target)


def main(executable):
    assets = ROOT / "website/assets"
    with tempfile.TemporaryDirectory(prefix="as-hike-", dir="/private/tmp") as directory:
        os.environ["APPSIM_RUST_ROOT"] = str(Path(directory) / "state")
        before, after, geometry = record(Client(executable), ROOT / "build/site-demo/Hike.app")
    (assets / "hike.png").write_bytes(before)
    (assets / "hike-saved.png").write_bytes(after)
    (assets / "hike.json").write_text(json.dumps(geometry) + "\n")
    print("Save hike → Hike saved → Save hike. Disposed.", geometry)


if __name__ == "__main__":
    main(sys.argv[1])
