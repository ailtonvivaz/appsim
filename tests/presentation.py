"""Exercise UIKit presentations through phone pixels, touch and app callbacks."""
import ctypes as ct
import re
import time
import unittest

from lifecycle import EngineCase, center
from visual_pairs import PROFILES, decode


# The titles belong to this fixture. Some UIKit versions expose a menu
# element's title but omit its identifier on the rendered row.
TITLES = {
    "alert.left": "Later", "alert.right": "Confirm",
    "choices.first": "Pine", "choices.second": "Cedar", "choices.third": "Maple",
    "sheet.first": "Duplicate", "sheet.second": "Remove", "sheet.cancel": "Cancel",
    "menu.first": "Small", "menu.second": "Large",
}


class Rect(ct.Structure):
    _fields_ = [(key, ct.c_double) for key in ("x", "y", "width", "height")]


def function(library, name, result, *arguments):
    fn = getattr(library, name)
    fn.restype = result
    fn.argtypes = arguments
    return fn


def host_window_visible(pid):
    """Use window metadata only. Never request names, host pixels or screen recording."""
    cg = ct.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = ct.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    ptr, index, uint = ct.c_void_p, ct.c_long, ct.c_uint32
    count = function(cf, "CFArrayGetCount", index, ptr)
    at = function(cf, "CFArrayGetValueAtIndex", ptr, ptr, index)
    get = function(cf, "CFDictionaryGetValue", ptr, ptr, ptr)
    number = function(cf, "CFNumberGetValue", ct.c_bool, ptr, index, ptr)
    bounds = function(cg, "CGRectMakeWithDictionaryRepresentation", ct.c_bool, ptr, ct.POINTER(Rect))
    displays = function(cg, "CGGetDisplaysWithRect", ct.c_int, Rect, uint, ptr, ptr)
    owner = ptr.in_dll(cg, "kCGWindowOwnerPID")
    alpha = ptr.in_dll(cg, "kCGWindowAlpha")
    frame = ptr.in_dll(cg, "kCGWindowBounds")
    windows = function(cg, "CGWindowListCopyWindowInfo", ptr, uint, uint)(1, 0)
    if not windows:
        raise AssertionError("Window metadata unavailable")
    try:
        for i in range(count(windows)):
            window, process = at(windows, i), ct.c_int()
            # kCFNumberIntType and kCFNumberDoubleType.
            field = get(window, owner)
            if not field or not number(field, 9, ct.byref(process)) or process.value != pid:
                continue
            field, opacity = get(window, alpha), ct.c_double()
            if not field or not number(field, 13, ct.byref(opacity)):
                raise AssertionError("Missing fixture window opacity")
            if opacity.value <= 0:
                continue
            field, rect = get(window, frame), Rect()
            if not field or not bounds(field, ct.byref(rect)):
                raise AssertionError("Missing fixture window bounds")
            display, matches = uint(), uint()
            if displays(rect, 1, ct.byref(display), ct.byref(matches)):
                raise AssertionError("Could not check window against active displays")
            if matches.value:
                return True
        return False
    finally:
        function(cf, "CFRelease", None, ptr)(windows)


def usable(item):
    _, _, width, height = item["frame"]
    return (width > 0 and height > 0
            and not any(item.get(flag) for flag in ("offscreen", "covered", "disabled")))


def match(nodes, key):
    candidates = [n for n in nodes if n.get("id") == key]
    if not candidates and key in TITLES:
        candidates = [n for n in nodes if n.get("label") == TITLES[key]]
    leaves = [n for n in candidates if n["role"] != "container"]
    # UIDatePicker can delegate accessibility to a child. Use the measured
    # compact control's bounds in that case, never the date's formatted text.
    hits = [n for n in (leaves or candidates) if usable(n)]
    return hits[0] if len(hits) == 1 else None


def calendar_row(nodes):
    # May 12, 13 and 14, 2032 are adjacent days in the same week. Require a
    # real row of cells, not a date string in the collapsed field or receipt.
    cells = {day: [] for day in (12, 13, 14)}
    for n in nodes:
        if not usable(n) or n["role"] == "container" or n["frame"][2] > 75:
            continue
        for key in ("id", "label", "value"):
            day = re.search(r"(?<!\d)(12|13|14)(?!\d)", n.get(key, ""))
            if day:
                cells[int(day[0])].append(n)
                break
    for first in cells[12]:
        for middle in cells[13]:
            for last in cells[14]:
                row = (first, middle, last)
                x, y = zip(*map(center, row))
                if (max(y) - min(y) <= 3 and 28 <= x[1] - x[0] <= 62
                        and abs((x[2] - x[1]) - (x[1] - x[0])) <= 3):
                    return row
    return None


def paint(pixels, frame):
    """Check the extent of the material and the contrast of its text or icon."""
    x, y, w, h = map(round, frame)
    left = min(w // 8, 5)
    samples = [pixels[j][4*i:4*i+3]
               for j in range(y + h // 8, y + h - h // 8, 2)
               for i in range(x + left, x + w - left, 2)]
    lit = sum(max(rgb) >= 110 for rgb in samples) / len(samples)
    brightness = [(r + 2 * g + b) / 4 for r, g, b in samples]
    return lit, max(brightness) - min(brightness)


class Presentation(EngineCase):
    def start(self, profile, language="en-US"):
        args = dict(self.inspect("presentation"), profile=profile, offline=True, language=language)
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.assertTrue(run.call("hello")["offline"])
        self.assertTrue(run.call("appearance", {"value": "light"}, self.client.reserve())["dispatched"])
        run.size = PROFILES[profile]
        run.pid = run.observer.record()["child"]["pid"]
        run.events = 0
        run.last_event = "idle"
        run.renew_at = time.monotonic() + 8
        return run

    def observe(self, run, *keys, expected=None, calendar=False, gone=()):
        # Compare the matched controls only. UIKit may animate other views
        # and a model frame can reach its final position ahead of the pixels.
        deadline = time.monotonic() + 6
        previous = None
        while True:
            for other in self.runs:
                if time.monotonic() >= other.renew_at:
                    other.manage("renew", ticket=self.client.reserve())
                    other.renew_at = time.monotonic() + 8
            # A desktop frame may be restored during a transition even if
            # the panel ends up in the right place once UIKit has settled.
            self.assertFalse(host_window_visible(run.pid), "fixture window visible on a host display")
            tree = run.call("tree", {"containers": True})
            nodes, g = tree["nodes"], tree["geometry"]
            items = calendar_row(nodes) if calendar else tuple(match(nodes, key) for key in keys)
            if (items and all(items) and not tree["partial"]
                    and not any(match(nodes, key) for key in gone)
                    and (expected is None or items[0].get("label") == expected)):
                signature = (g["revision"], [n["frame"] for n in items])
                if previous != signature:
                    previous, since = signature, time.monotonic()
                elif time.monotonic() - since >= .30:
                    width, height, top = run.size
                    self.assertEqual((g["width"], g["height"], g["scale"]), (width, height, 3))
                    self.assertEqual(g["visual"]["idiom"], "phone")
                    self.assertIn(g["visual"]["titlebar"], ("absent", "hidden"))
                    for n in items:
                        x, y, w, h = n["frame"]
                        self.assertTrue(0 <= x < x + w <= width + 1 and top <= y < y + h <= height + 1, n)
                    return g, items
            else:
                previous = None
            if time.monotonic() >= deadline:
                self.assertFalse(host_window_visible(run.pid), "presentation escaped to a host display")
                seen = [(n.get("id"), n.get("label"), n["frame"]) for n in nodes if n.get("id") or n.get("label")]
                self.fail(f"Missing {keys} expected={expected} calendar={calendar} partial={tree['partial']}: {seen}")
            time.sleep(.05)

    def touch(self, run, g, point):
        x, y = point
        args = {"x": x, "y": y, "revision": g["revision"]}
        self.assertTrue(run.call("touch", args, self.client.reserve())["dispatched"])

    def open(self, run, key):
        receipt = f"{run.events} {run.last_event}"
        g, (_, trigger) = self.observe(run, "receipt", key, expected=receipt)
        self.touch(run, g, center(trigger))
        return trigger

    def completed(self, run, event, *gone):
        run.events += 1
        run.last_event = event
        self.observe(run, "receipt", "alert", expected=f"{run.events} {event}", gone=gone)

    def painted(self, run, g, items, *, calendar=False):
        width, height, top = run.size
        deadline = time.monotonic() + 4
        settled = None
        while True:
            shot = run.call("shot", {"scale": 1})
            self.assertEqual(shot["geometry"]["revision"], g["revision"])
            _, rows = decode(shot["data"], width, height, "srgb")
            pixels = list(rows)
            # Translucent material over the dark fixture can be much dimmer
            # than white. Require a surface over the backing color (max 97),
            # local glyph contrast and stable painted rows before touching.
            # The selected calendar day is inverted inside a dark disc.
            marks = [paint(pixels, n["frame"]) for n in items]
            outside, _ = paint(pixels, (18, top + 12, 40, 32))
            strong = sum(lit > .30 for lit, _ in marks)
            required = len(items) - (1 if calendar else 0)
            if strong >= required and all(span > 24 for _, span in marks) and outside < .15:
                if settled is None:
                    settled = time.monotonic()
                elif time.monotonic() - settled >= .24:
                    return
            else:
                settled = None
            if time.monotonic() >= deadline:
                self.fail(f"Panel missing from phone capture: marks={marks}, outside={outside}")
            time.sleep(.06)

    def choose(self, run, kind, choice):
        anchor = self.open(run, kind)
        keys = [key for key in TITLES if key.startswith(kind + ".")]
        g, items = self.observe(run, *keys)
        width, height, _ = run.size
        x, y = zip(*map(center, items))
        if kind == "alert":
            self.assertAlmostEqual(y[0], y[1], delta=3)
            self.assertLess(x[0], width / 2 - 28)
            self.assertGreater(x[1], width / 2 + 28)
            self.assertAlmostEqual(sum(x) / 2, width / 2, delta=10)
            self.assertTrue(.45 * height < y[0] < .65 * height, items)
        else:
            self.assertTrue(all(b - a >= 32 for a, b in zip(y, y[1:])), items)
            self.assertLessEqual(max(x) - min(x), 20, items)
            if kind == "menu":
                ax, ay = center(anchor)
                self.assertLess(abs(x[0] - ax), 120)
                self.assertLess(min(abs(yi - ay) for yi in y), 105)
            else:
                self.assertAlmostEqual(x[0], width / 2, delta=14)
                if kind == "choices":
                    self.assertTrue(.42 * height < y[1] < .65 * height, items)
                else:
                    self.assertGreater(y[0], .55 * height)
                    self.assertGreater(y[-1], .82 * height)
        self.painted(run, g, items)
        self.touch(run, g, center(items[choice]))
        self.completed(run, keys[choice], *keys)

    def test_alerts_and_action_sheet(self):
        for profile in PROFILES:
            run = self.start(profile)
            for kind, choices in (("alert", (1, 0)), ("choices", (1, 2)), ("sheet", (0, 2))):
                with self.subTest(profile=profile, kind=kind):
                    for choice in choices:
                        self.choose(run, kind, choice)

    def test_local_menu(self):
        for profile in PROFILES:
            with self.subTest(profile=profile):
                run = self.start(profile)
                for choice in (1, 0):
                    self.choose(run, "menu", choice)

    def test_page_sheet_and_explicit_dismissal(self):
        for profile, (width, height, _) in PROFILES.items():
            with self.subTest(profile=profile):
                run = self.start(profile)
                for count in (1, 0, 1, 0):
                    self.open(run, "page")
                    keys = ("page.count", "page.panel", "page.apply", "page.dismiss")
                    g, (_, panel, apply, dismiss) = self.observe(run, *keys, expected="0")
                    x, y, w, h = panel["frame"]
                    self.assertAlmostEqual(x + w / 2, width / 2, delta=4)
                    self.assertGreater(w, .8 * width)
                    self.assertTrue(.35 * height < y < .65 * height and y + h > height - 46, panel)
                    self.assertTrue(y < center(apply)[1] < center(dismiss)[1] < y + h)
                    self.painted(run, g, (apply, dismiss))
                    if count:
                        self.touch(run, g, center(apply))
                        g, (_, dismiss) = self.observe(run, "page.count", "page.dismiss", expected="1")
                    self.touch(run, g, center(dismiss))
                    self.completed(run, f"page.dismiss.{count}", *keys)

    def test_compact_date_changes_and_reopens(self):
        for profile, (width, height, top) in PROFILES.items():
            with self.subTest(profile=profile):
                run = self.start(profile)
                for day in (13, 14):
                    trigger = self.open(run, "date")
                    self.assertLess(trigger["frame"][3], 70)
                    self.assertLess(trigger["frame"][2], .75 * width)
                    g, row = self.observe(run, calendar=True)
                    self.assertTrue(.15 * height < center(row[1])[1] < .85 * height)
                    self.painted(run, g, row, calendar=True)
                    self.touch(run, g, center(row[day - 12]))
                    # Some UIKit releases leave the calendar open after a
                    # selection. Only dismiss when the grid is still there.
                    self.assertTrue(run.call("settle", {"quiet_ms": 350})["stable"])
                    tree = run.call("tree")
                    if calendar_row(tree["nodes"]):
                        self.touch(run, tree["geometry"], (15, top + 10))
                    self.completed(run, f"date.2032-05-{day}")
                    self.assertIsNone(calendar_row(run.call("tree")["nodes"]))

    def test_encoded_share_previews_and_saves_without_external_extensions(self):
        for profile, language in zip(PROFILES, ("pt-BR", "en-US")):
            run = self.start(profile, language)
            portuguese = language == "pt-BR"
            folder = self.root / "instances" / run.target["instance"] / "home" / "Files"
            seen = set()
            for index, extension in enumerate(("png", "jpg", "dat", "png")):
                with self.subTest(language=language, index=index):
                    self.open(run, "share.bytes")
                    g, buttons = self.observe(run, "appsim.share.copy", "appsim.share.save")
                    self.assertEqual([n["label"] for n in buttons],
                                     ["Copiar", "Salvar em Arquivos"] if portuguese else ["Copy", "Save to Files"])
                    title = ("Documento" if portuguese else "Document") if extension == "dat" else (
                        "Imagem" if portuguese else "Image")
                    self.assertIn(title, [n.get("label") for n in run.call("tree")["nodes"]])
                    self.painted(run, g, buttons)
                    width, height, _ = run.size
                    _, rows = decode(run.call("shot", {"scale": 1})["data"], width, height, "srgb")
                    magenta = sum(1 for row in rows for r, green, b in zip(row[::4], row[1::4], row[2::4])
                                  if r > 200 and green < 60 and b > 200)
                    if extension == "dat":
                        self.assertLess(magenta, 10)
                    else:
                        self.assertGreater(magenta, 1700)
                    self.touch(run, g, center(buttons[1]))
                    self.completed(run, "share.saved", "appsim.share.save")
                    files = set(folder.iterdir())
                    self.assertTrue(seen < files)
                    new, = files - seen
                    seen = files
                    self.assertIn(new.suffix, {".jpeg", ".jpg"} if extension == "jpg" else {"." + extension})
                    self.assertEqual(new.stat().st_mode & 0o777, 0o600)
                    raw = new.read_bytes()
                    if extension == "dat":
                        self.assertEqual(len(raw), 16)
                        self.assertTrue(raw.startswith(b"\x89PNG"))
                    elif extension == "png":
                        self.assertTrue(raw.startswith(b"\x89PNG") and raw.endswith(b"IEND\xaeB\x60\x82"))
                    else:
                        self.assertTrue(raw.startswith(b"\xff\xd8") and raw.endswith(b"\xff\xd9"))
            self.assertEqual(run.call("clipboard")["text"], "")

    def test_share_copy_is_local_to_each_open_phone(self):
        first, second = (self.start(profile) for profile in PROFILES)
        for run, sentinel in ((first, "first"), (second, "second")):
            self.assertEqual(run.call("clipboard")["text"], "")
            self.assertTrue(run.call("set_clipboard", {"text": sentinel}, self.client.reserve())["dispatched"])
            self.open(run, "share")
        for run, sibling, before, other in ((first, second, "first", "second"),
                                             (second, first, "second", "Phone note 2")):
            for index in (1, 2):
                if index == 2:
                    self.open(run, "share")
                g, (copy,) = self.observe(run, "appsim.share.copy")
                width, height, _ = run.size
                self.assertEqual(copy["role"], "button")
                preview = f"Phone note {index}"
                self.assertIn(preview, [n.get("label") for n in run.call("tree")["nodes"]])
                x, y = center(copy)
                self.assertTrue(x < .42 * width and .74 * height < y < height - 30, copy)
                self.painted(run, g, (copy,))
                self.assertEqual(run.call("clipboard")["text"], before)
                self.assertEqual(sibling.call("clipboard")["text"], other)
                self.touch(run, g, (x, y))
                self.completed(run, "share.copied", "appsim.share.copy")
                before = preview
                self.assertEqual(run.call("clipboard")["text"], before)
                self.assertEqual(sibling.call("clipboard")["text"], other)


if __name__ == "__main__":
    unittest.main(verbosity=2)
