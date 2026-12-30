"""Offline comparison of two unmodified 3x phone captures.

Run with reference A.json B.json or repeatability A.json B.json. Each sidecar
describes its same-stem PNG. Origins are declarations by the collector. SHA-256
binds a declaration to bytes but cannot authenticate the capture device.
"""
import hashlib
import json
from pathlib import Path
import struct
import sys
import unittest
import zlib


PROFILES = {"iphone-17-pro": (402, 874, 62), "iphone-15-pro": (393, 852, 59)}
MATCH = "profile orientation build runtime language theme text_size screen state scale color".split()
PNG = b"\x89PNG\r\n\x1a\n"
MAX_PNG = 16 * 1024 * 1024


class InvalidPair(ValueError):
    """Only fixed, public error codes may reach the report."""


def require(condition, code="invalid_png"):
    if not condition:
        raise InvalidPair(code)


def geometry(mode, a, b):
    for meta in (a, b):
        require(isinstance(meta, dict) and set(meta) == {*MATCH, "origin", "sha256"},
                "invalid_manifest")
        require(all(isinstance(v, str) and v.strip() == v and v
                    for k, v in meta.items() if k != "scale"), "invalid_manifest")
        require(type(meta["scale"]) is int and meta["scale"] == 3
                and meta["profile"] in PROFILES and meta["orientation"] in ("portrait", "landscape")
                and meta["theme"] in ("light", "dark") and meta["color"] in ("srgb", "display-p3"),
                "unsupported_capture")
    require(mode in ("reference", "repeatability"), "invalid_mode")
    allowed = ("ios-device", "ios-simulator") if mode == "reference" else ("appsim",)
    require(a["origin"] in allowed and b["origin"] == "appsim", "invalid_origin")
    for key in MATCH:
        require(a[key] == b[key], "mismatch_" + key)
    w, h, top = PROFILES[a["profile"]]
    if a["orientation"] == "landscape":
        w, h, edges = h, w, (0, top, 20, top)
    else:
        edges = (top, 0, 34, 0)
    return w * 3, h * 3, tuple(edge * 3 for edge in edges)


def inflate(data, limit):
    stream = zlib.decompressobj()
    raw = stream.decompress(data, limit + 1)
    require(stream.eof and not stream.unused_data and len(raw) <= limit)
    return raw


def decode(data, width, height, color):
    """Validate a single noninterlaced RGB/RGBA PNG before unfiltering it."""
    require(len(data) <= MAX_PNG and data.startswith(PNG))
    pos, channels = len(PNG), 0
    compressed, tags = bytearray(), {}
    started = finished = False
    while True:
        require(pos + 12 <= len(data))
        size, name = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + size
        require(end + 4 <= len(data) and name.isalpha() and name[2:3].isupper())
        require(zlib.crc32(data[pos + 4:end]) == struct.unpack_from(">I", data, end)[0])
        body = data[pos + 8:end]
        pos = end + 4
        if not channels:
            require(name == b"IHDR" and size == 13)
            w, h, depth, kind, compression, filtering, interlace = struct.unpack(">IIBBBBB", body)
            require((w, h) == (width, height), "wrong_dimensions")
            require(depth == 8 and kind in (2, 6) and not (compression or filtering or interlace))
            channels = 3 if kind == 2 else 4
        elif name == b"IDAT":
            require(not finished)
            started = True
            compressed.extend(body)
        elif name == b"IEND":
            require(size == 0 and pos == len(data) and compressed)
            break
        else:
            finished = started
            # Reject animation, separate transparency and unsupported critical chunks.
            require(name[0:1].islower() and name not in (b"acTL", b"fcTL", b"fdAT", b"tRNS"))
            if name in (b"iCCP", b"sRGB", b"cICP", b"gAMA", b"cHRM"):
                require(not started and name not in tags)
                if name == b"iCCP":
                    label, _, profile = body.partition(b"\0")
                    require(1 <= len(label) <= 79 and profile.startswith(b"\0") and b"sRGB" not in tags)
                    body = inflate(profile[1:], 1024 * 1024)
                    require(len(body) >= 128 and body[36:40] == b"acsp" and body[16:20] == b"RGB ")
                elif name == b"sRGB":
                    require(size == 1 and body[0] <= 3 and b"iCCP" not in tags)
                    require(color == "srgb", "mismatch_color")
                else:
                    require(size == (32 if name == b"cHRM" else 4))
                tags[name] = body
    stride = width * channels + 1
    raw = inflate(compressed, stride * height)
    require(len(raw) == stride * height)
    return tags, rows(raw, stride, channels)


def rows(raw, stride, channels):
    previous = bytearray(stride - 1)
    for offset in range(0, len(raw), stride):
        method = raw[offset]
        require(method <= 4)
        row = bytearray(raw[offset + 1:offset + stride])
        if method:
            for i, value in enumerate(row):
                left = row[i - channels] if i >= channels else 0
                up = previous[i]
                if method == 4:
                    corner = previous[i - channels] if i >= channels else 0
                    a, b = abs(up - corner), abs(left - corner)
                    c = abs(left + up - 2 * corner)
                    predict = left if a <= b and a <= c else up if b <= c else corner
                else:
                    predict = left if method == 1 else up if method == 2 else (left + up) // 2
                row[i] = (value + predict) & 255
        previous = row
        if channels == 3:
            opaque = bytearray(b"\xff") * ((stride - 1) // 3 * 4)
            for c in range(3):
                opaque[c::4] = row[c::3]
            yield opaque
        else:
            yield row


class Area:
    def __init__(self, pixels):
        self.pixels = pixels
        self.count = self.maximum = 0

    def mark(self, x, y, delta):
        if not self.count:
            self.left = self.right = x
            self.top = y
        self.left = min(self.left, x)
        self.right = max(self.right, x)
        self.bottom = y  # Rows arrive in image order.
        self.count += 1
        self.maximum = max(self.maximum, delta)

    def report(self):
        box = None
        if self.count:
            box = [self.left, self.top, self.right - self.left + 1, self.bottom - self.top + 1]
        return dict(pixels=self.pixels, different=self.count, max_delta=self.maximum, bounds=box)


def differences(first, second, width, height, edges):
    """Partition every pixel once. Top and bottom include the corners."""
    top, left, bottom, right = edges
    middle = height - top - bottom
    regions = dict(top=Area(width * top), left=Area(left * middle),
                   content=Area((width - left - right) * middle),
                   right=Area(right * middle), bottom=Area(width * bottom))
    total = Area(width * height)
    for y, (a, b) in enumerate(zip(first, second, strict=True)):
        if a == b:
            continue
        band = "top" if y < top else "bottom" if y >= height - bottom else None
        for x, (p, q) in enumerate(zip(memoryview(a).cast("I"), memoryview(b).cast("I"))):
            if p == q:
                continue
            key = band or ("left" if x < left else "right" if x >= width - right else "content")
            delta = max(abs(a[i] - b[i]) for i in range(x * 4, x * 4 + 4))
            regions[key].mark(x, y, delta)
            total.mark(x, y, delta)
    return dict(width=width, height=height, equal=total.count == 0, total=total.report(),
                regions={key: region.report() for key, region in regions.items()})


def compare(mode, a, png_a, b, png_b):
    width, height, edges = geometry(mode, a, b)
    for meta, png in ((a, png_a), (b, png_b)):
        require(hashlib.sha256(png).hexdigest() == meta["sha256"], "digest_mismatch")
    tags_a, first = decode(png_a, width, height, a["color"])
    tags_b, second = decode(png_b, width, height, b["color"])
    require(tags_a == tags_b, "mismatch_color_tags")
    return dict(mode=mode, provenance="declared", **differences(first, second, width, height, edges))


def read(path, limit):
    require(path.is_file(), "missing_file")
    with path.open("rb") as source:
        data = source.read(limit + 1)
    require(len(data) <= limit, "file_too_large")
    return data


def unique_fields(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs), "invalid_manifest")
    return fields


def compare_files(mode, left, right):
    a, b = Path(left), Path(right)
    require(a.suffix == b.suffix == ".json", "invalid_manifest")
    image_a, image_b = a.with_suffix(".png"), b.with_suffix(".png")
    require(not a.samefile(b) and not image_a.samefile(image_b), "same_file")
    first, second = (json.loads(read(p, 16384), object_pairs_hook=unique_fields) for p in (a, b))
    return compare(mode, first, read(image_a, MAX_PNG), second, read(image_b, MAX_PNG))


def main(args):
    try:
        require(len(args) == 3, "usage_mode_and_two_manifests")
        result = compare_files(*args)
    except InvalidPair as error:
        result = {"error": str(error)}
    except (OSError, ValueError, RecursionError, zlib.error, struct.error):
        result = {"error": "unreadable_pair"}
    print(json.dumps(result, separators=(",", ":")))
    return 2 if "error" in result else 0 if result["equal"] else 1


class VisualPairs(unittest.TestCase):
    @staticmethod
    def png(w, h, raw, kind=6):
        def chunk(name, body):
            return struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))

        head = struct.pack(">IIBBBBB", w, h, 8, kind, 0, 0, 0)
        return PNG + chunk(b"IHDR", head) + chunk(b"IDAT", zlib.compress(raw, 1)) + chunk(b"IEND", b"")

    def test_filters_and_rejections(self):
        encoded = [(10, 20), (9, 16), (3, 1), (5, 253), (3, 3)]
        raw = b"".join(bytes([i] + [a] * 3 + [b] * 3) for i, (a, b) in enumerate(encoded))
        data = self.png(2, 5, raw, 2)
        _, pixels = decode(data, 2, 5, "srgb")
        expected = [(10, 20), (9, 25), (12, 26), (11, 15), (14, 18)]
        self.assertEqual(list(pixels), [bytes([a] * 3 + [255] + [b] * 3 + [255]) for a, b in expected])
        for bad in (data[:-1], data + b"x", data[:-1] + b"x", self.png(2, 5, raw, 3),
                    self.png(2, 5, raw + b"x", 2), self.png(2, 5, b"\5" + raw[1:], 2)):
            with self.assertRaises(InvalidPair):
                list(decode(bad, 2, 5, "srgb")[1])

    def test_all_edges_and_alpha(self):
        first = [bytes(24)] * 5
        second = [bytearray(row) for row in first]
        for x, y in [(0, 0), (0, 1), (2, 2), (3, 2), (5, 3), (5, 4)]:
            second[y][x * 4 + 3] = x + 1
        result = differences(first, second, 6, 5, (1, 1, 1, 1))
        self.assertEqual(result["total"], dict(pixels=30, different=6, max_delta=6, bounds=[0, 0, 6, 5]))
        self.assertEqual(result["regions"]["content"],
                         dict(pixels=12, different=2, max_delta=4, bounds=[2, 2, 2, 1]))
        for edge in ("top", "left", "right", "bottom"):
            self.assertEqual(result["regions"][edge]["different"], 1)

    def test_profiles_and_provenance(self):
        for profile, (w, h, top) in PROFILES.items():
            for orientation, width, height in (("portrait", w * 3, h * 3), ("landscape", h * 3, w * 3)):
                png = self.png(width, height, (b"\0" + b"\0\0\0\xff" * width) * height)
                meta = dict(origin="appsim", profile=profile, orientation=orientation, scale=3, build="private",
                            runtime="26.0", language="en-US", theme="light", text_size="L", screen="private",
                            state="initial", color="srgb", sha256=hashlib.sha256(png).hexdigest())
                result = compare("repeatability", meta, png, meta, png)
                self.assertEqual(result["mode"], "repeatability")
                self.assertIsNone(result["total"]["bounds"])
                self.assertEqual(sum(r["pixels"] for r in result["regions"].values()), width * height)
                self.assertNotIn("private", json.dumps(result))
                edges = (top * 3, 0, 102, 0) if orientation == "portrait" else (0, top * 3, 60, top * 3)
                self.assertEqual(geometry("repeatability", meta, meta), (width, height, edges))
        rgb = self.png(width, height, bytes((width * 3 + 1) * height), 2)
        reference = dict(meta, origin="ios-simulator", sha256=hashlib.sha256(rgb).hexdigest())
        self.assertTrue(compare("reference", reference, rgb, meta, png)["equal"])
        for bad in [meta, dict(reference, sha256="wrong"), dict(reference, scale=3.0),
                    *(dict(reference, **{key: "other"}) for key in MATCH)]:
            with self.assertRaises(InvalidPair):
                compare("reference", bad, rgb, meta, png)


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        unittest.main(argv=["visual_pairs"], verbosity=2)
    else:
        sys.exit(main(sys.argv[1:]))
