"""Validate the static preview without a browser, network or engine installation."""
from html.parser import HTMLParser
import hashlib
import json
import re
import struct
import subprocess
import zlib
from urllib.parse import unquote, urlsplit

from build import ASSETS, NAV, OUT, PAGES, PUBLIC, SITE, SOURCES

OUTBOUND = {"https://github.com/ailtonvivaz/appsim", "https://gettrail.dev", "https://github.com/ailtonvivaz/trail", "mailto:contact@ailton.dev"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.path = path
        self.ids = set()
        self.links = []
        self.headings = self.mains = 0
        self.indexable = False
        self.mobile = False
        self.guides = []
        self.in_guides = False
        self.expanded = False
        self.current = []
        html = path.read_text()
        require("{{" not in html and "file://" not in html, f"Unexpected template or local path in {path}")
        self.feed(html)
        self.close()
        require(self.headings == self.mains == 1 and self.indexable, f"Invalid page structure in {path}")
        require(self.mobile, f"Missing mobile viewport in {path}")
        if path.stem != "index":
            ordered = [f"{slug}.html" for group in NAV.values() for slug in group]
            require(self.guides == ordered, f"Missing or unordered guide links in {path}")
            selected = "examples.html" if path.stem in SOURCES else path.name
            require(self.current == [selected], f"Current guide is missing or collapsed in {path}")

    def handle_starttag(self, tag, attrs):
        fields = dict(attrs)
        self.headings += tag == "h1"
        self.mains += tag == "main"
        if tag == "meta" and fields.get("name") == "robots":
            self.indexable = fields["content"] == "index, follow"
        if tag == "meta" and fields.get("name") == "viewport":
            self.mobile = "width=device-width" in fields["content"]
        if tag == "nav" and fields.get("id") == "guides":
            self.in_guides = True
        if self.in_guides and tag == "details":
            self.expanded = "open" in fields
        if self.in_guides and tag == "a":
            self.guides.append(fields["href"])
            if "aria-current" in fields:
                require(self.expanded, f"Current section is closed in {self.path}")
                self.current.append(fields["href"])
        if "id" in fields:
            name = fields["id"]
            require(name and name not in self.ids, f"Duplicate or empty ID {name} in {self.path}")
            self.ids.add(name)
        if tag == "img":
            require("alt" in fields, f"Missing image alternative in {self.path}")
        for key in ("href", "src"):
            if key in fields:
                url = fields[key]
                if tag == "a" and url in OUTBOUND:
                    continue
                self.links.append(url)
        for key in ("aria-controls", "aria-labelledby", "aria-describedby"):
            self.links.extend("#" + name for name in fields.get(key, "").split())

    def handle_endtag(self, tag):
        if tag == "nav":
            self.in_guides = False
        if tag == "details":
            self.expanded = False


def check_link(pages, source, url):
    parsed = urlsplit(url)
    require(url and not (parsed.scheme or parsed.netloc or parsed.query), f"Unexpected URL in {source}: {url}")
    path = (source.parent / unquote(parsed.path)).resolve() if parsed.path else source
    require(path.is_relative_to(OUT) and path.is_file(), f"Broken target from {source}: {url}")
    if parsed.fragment:
        require(path in pages and unquote(parsed.fragment) in pages[path].ids, f"Broken anchor from {source}: {url}")
    return path


def check_capture():
    meta = json.loads((SITE / "assets/hike.json").read_text())
    width, height = meta["width"], meta["height"]
    x, y, w, h = meta["button"]
    require((width, height) == (402, 874) and 0 <= x < x+w <= width and 0 <= y < y+h <= height,
            "Invalid replay coordinates")
    states = []
    for name in ("hike.png", "hike-saved.png"):
        data = (OUT / "assets" / name).read_bytes()
        require(data.startswith(b"\x89PNG\r\n\x1a\n") and struct.unpack(">II", data[16:24]) == (2*width, 2*height),
                f"Invalid replay frame {name}")
        offset = 8
        while offset < len(data):
            size, kind = struct.unpack_from(">I4s", data, offset)
            require(kind in (b"IHDR", b"IDAT", b"IEND", b"sRGB", b"pHYs", b"iDOT", b"eXIf"),
                    f"Unexpected metadata {kind} in {name}")
            chunk = data[offset+4:offset+8+size]
            crc = struct.unpack_from(">I", data, offset + 8 + size)[0]
            require(zlib.crc32(chunk) == crc, f"Corrupt chunk in {name}")
            if kind == b"eXIf":
                # The reviewed native capture carries only dimensions, color space,
                # orientation and resolution. A different EXIF block needs review.
                digest = hashlib.sha256(chunk[4:]).hexdigest()
                require(digest == "334ecddb014ed0afb57fd4086711253022e35a518f3331bd07406c76d148615d",
                        f"Unreviewed image metadata in {name}")
            offset += 12 + size
        require(offset == len(data) and kind == b"IEND", f"Truncated replay asset {name}")
        states.append(data)
    require(states[0] != states[1], "The replay must show two states")


def check():
    guides = {p for p in PUBLIC if p.startswith("docs/rust-foundation/") and p.endswith(".md")}
    missing = guides - {path for _, path in PAGES.values()}
    require(not missing, f"Public guides missing from the site: {sorted(missing)}")
    order = [slug for group in NAV.values() for slug in group]
    require(len(order) == len(PAGES) and set(order) == set(PAGES), "Each page needs one guide link")
    require(not set(PAGES).intersection(SOURCES), "Source listing shadows a guide")
    paths = {OUT / f"{slug}.html" for slug in ["index", *PAGES, *SOURCES]}
    assets = {OUT / "assets" / name for name in (*ASSETS, "search.js")}
    require(OUT.resolve() == OUT and not any(p.is_symlink() for p in OUT.rglob("*")), "Unexpected symlink")
    require({p for p in OUT.rglob("*") if p.is_file()} == paths | assets, "Missing or unexpected output files")
    pages = {path: Page(path) for path in paths}
    targets = {source: {check_link(pages, source, url) for url in page.links}
               for source, page in pages.items()}
    reachable, queue = set(), [OUT / "index.html"]
    while queue:
        current = queue.pop()
        if current not in reachable:
            reachable.add(current)
            queue.extend(targets.get(current, []))
    require(paths <= reachable, f"Unreachable pages: {paths - reachable}")
    css = OUT / "assets/site.css"
    for url in re.findall(r'url\("([^"]+)"\)', css.read_text()):
        check_link(pages, css, url)
    index = (OUT / "assets/search.js").read_text()
    items = json.loads(index.removeprefix("window.appsimDocs=").strip().removesuffix(";"))
    for _, _, link, _ in items:
        check_link(pages, OUT / "index.html", link)
    require(len(set(item[2] for item in items)) == len(items), "Duplicate search result")
    require({item[2] for item in items if "#" not in item[2]} == {p.name for p in paths if p.name != "index.html"},
            "Missing search page")
    for name in ASSETS:
        require((OUT / "assets" / name).read_bytes() == (SITE / "assets" / name).read_bytes(), f"Stale asset {name}")
    for name in ("site.js", "search.js"):
        subprocess.run(["node", "--check", OUT / "assets" / name], check=True)
    check_capture()
    print(f"Verified {len(pages)} pages, {sum(len(page.links) for page in pages.values())} local references, "
          f"{len(items)} search results and both replay frames.")


if __name__ == "__main__":
    check()
