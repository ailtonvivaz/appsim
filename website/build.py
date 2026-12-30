"""Build the static documentation using a closed list of source files."""
from html import escape, unescape
from pathlib import Path
import json
import posixpath
import re
import subprocess
import textwrap
import tomllib

SITE = Path(__file__).resolve().parent
ROOT = SITE.parent
OUT = ROOT / "build/website"
SELECTION = ROOT / "release/files.txt"
if SELECTION.exists():
    PUBLIC = set(SELECTION.read_text().splitlines())
    OVERLAY = "release/source/"
else:
    PUBLIC = {p.relative_to(ROOT).as_posix() for p in ROOT.rglob("*")
              if p.is_file() and not p.is_symlink()}
    OVERLAY = ""
ASSETS = (
    "mark.svg", "contours.svg", "trail.svg", "hike.png", "hike-saved.png", "site.css", "site.js",
    "fonts/geist-latin.woff2", "fonts/fraunces-italic-latin.woff2",
    "fonts/LICENSE-geist.txt", "fonts/LICENSE-fraunces.txt",
)
PAGES = {
    "start": ("Quickstart", "website/guides/start.md"),
    "features": ("Features and limits", "website/guides/features.md"),
    "examples": ("Examples", "website/guides/examples.md"),
    "integration": ("Connect a tool", "docs/integration.md"),
    "tools": ("Testing tools", "docs/rust-foundation/tools.md"),
    "reader": ("Silent screen reader", "docs/rust-foundation/reader.md"),
    "biometrics": ("Biometric prompts", "docs/rust-foundation/biometrics.md"),
    "user-notifications": ("Notification taps", "docs/rust-foundation/user-notifications.md"),
    "sample-libraries": ("Sample libraries", "docs/rust-foundation/sample-libraries.md"),
    "regional-clock": ("Dates and time zones", "docs/rust-foundation/regional-clock.md"),
    "motion": ("Motion and shake", "docs/rust-foundation/motion.md"),
    "bluetooth": ("Bluetooth LE", "docs/rust-foundation/bluetooth.md"),
    "diagnostics": ("Diagnostics", "docs/rust-foundation/diagnostics.md"),
    "app-data": ("App data", "docs/rust-foundation/app-data.md"),
    "network-flows": ("Loopback HTTP", "docs/rust-foundation/network-flows.md"),
    "audio-output": ("Audio and video", "docs/rust-foundation/audio-output.md"),
    "metro": ("React Native and Metro", "docs/rust-foundation/metro.md"),
    "extended-profiles": ("Display profiles", "docs/rust-foundation/extended-profiles.md"),
    "appearance": ("Phone appearance", "docs/rust-foundation/visual.md"),
    "viewer": ("Viewer controls", "viewer/README.md"),
    "protocol": ("Client protocol", "docs/rust-foundation/protocol.md"),
    "build": ("Build and test", "docs/rust-foundation/README.md"),
    "contribute": ("Contributing", OVERLAY + "CONTRIBUTING.md"),
    "security": ("Security", OVERLAY + "SECURITY.md"),
    "releasing": ("Release guide", OVERLAY + "RELEASING.md"),
    "license": ("License and credits", "LICENSE"),
}
SOURCES = {
    "python": ("Python", "examples/counter.py"),
    "rust": ("Rust", "examples/counter.rs"),
    "swift": ("Swift", "examples/counter.swift"),
    "node": ("Node.js", "examples/inspect.mjs"),
    "checkout": ("WebKit checkout", "examples/pix_checkout.py"),
    "reader-client": ("Rust reader", "examples/reader.rs"),
    "metro-logs": ("Metro console", "examples/metro-logs.mjs"),
    "record-audio": ("Python recorder", "examples/record_audio.py"),
    "audio-writer": ("Swift movie writer", "examples/record_audio.swift"),
    "hike": ("Hike.swift", "website/demo/Hike.swift"),
    "landscape": ("Landscape.swift", "website/demo/Landscape.swift"),
    "plist": ("Info.plist", "website/demo/Info.plist"),
}
NAV = {
    "Get started": ["start", "features", "examples", "integration"],
    "Test scenarios": ["tools", "reader", "biometrics", "user-notifications",
                       "sample-libraries", "regional-clock", "motion", "bluetooth"],
    "Inspect a run": ["diagnostics", "app-data", "network-flows", "audio-output", "metro"],
    "Display and viewer": ["extended-profiles", "appearance", "viewer"],
    "Reference": ["protocol", "build"],
    "Project": ["contribute", "releasing", "security", "license"],
}
SLUGS = {p.removeprefix("release/source/"): k for k, (_, p) in (PAGES | SOURCES).items()}
BRAND = '<a class="brand" href="index.html"><img src="assets/mark.svg" alt="" width="37" height="37">appsim</a>'
ARROW = '<svg class="icon"><use href="#arrow"/></svg>'
CURRENT = ' aria-current="page"'
HEADING = re.compile(r'<h([123]) id="([^"]+)">(.+?)</h\1>')


def read(source):
    if not source.startswith("website/") and source not in PUBLIC:
        raise ValueError(f"Source outside the public selection: {source}")
    path = ROOT / source
    if path.resolve() != path:
        raise ValueError(f"Unexpected source symlink: {source}")
    return path.read_text()


def render(name, **values):
    return re.sub(r"{{(\w+)}}", lambda m: values[m[1]], (SITE / name).read_text())


def plain(markup):
    return " ".join(unescape(re.sub("<[^>]+>", " ", markup)).split())


def markdown(source, content):
    html = subprocess.run(
        ["pandoc", "--from=gfm-raw_html", "--to=html5", "--wrap=none", "--syntax-highlighting=none"],
        input=content, text=True, check=True, capture_output=True,
    ).stdout

    def resolve(match):
        href, title = match.groups()
        if href.startswith(("#", "https://", "mailto:")) or source.startswith("website/"):
            return match[0]
        folder = posixpath.dirname(source.removeprefix("release/source/"))
        relative, sep, anchor = href.partition("#")
        path = posixpath.normpath(posixpath.join(folder, relative))
        if path in SLUGS:
            return f'<a href="{SLUGS[path]}.html{sep}{anchor}">{title}</a>'
        if path not in PUBLIC:
            raise ValueError(f"Unreviewed link from {source}: {path}")
        # Keep paths to implementation details useful without embedding the
        # native layer, regression suite or a private repository URL.
        if plain(title) == path:
            return f"<code>{escape(path)}</code>"
        return f'{title} (<code>{escape(path)}</code>)'

    return re.sub(r'<a href="([^"]+)">(.+?)</a>', resolve, html, flags=re.S)


def page(slug, title, description, body):
    tools = slug in NAV["Test scenarios"] or slug in NAV["Inspect a run"]
    docs = slug in PAGES and slug not in ("examples", "features") and not tools
    active = CURRENT if slug in ("features", "tools", "start", "examples") else ' aria-current="location"'
    return render("shell.html", kind="home" if slug == "index" else "docs",
                  title=escape(title), description=escape(description), content=body, brand=BRAND,
                  features=active if slug == "features" else "", docs=active if docs else "",
                  tools=active if tools else "",
                  examples=active if slug == "examples" or slug in SOURCES else "")


def home():
    geometry = json.loads((SITE / "assets/hike.json").read_text())
    w, h = geometry["width"], geometry["height"]
    x, y, bw, bh = geometry["button"]
    button = f"left:{100*x/w:.5f}%;top:{100*y/h:.5f}%;width:{100*bw/w:.5f}%;height:{100*bh/h:.5f}%"
    # Take the runnable commands from the guide so the home page cannot drift.
    guide = read(PAGES["examples"][1])
    blocks = dict(re.findall(r"^## ([^\n]+)\n(?:(?!^## ).)*?^```sh\n(.+?)\n```", guide, re.S | re.M))
    setup = blocks["Prepare the counter"]
    tabs, commands = [], []
    for slug in ("python", "rust", "swift", "node"):
        label = SOURCES[slug][0]
        tabs.append(f'<button role="tab" id="tab-{slug}" aria-controls="panel-{slug}" '
                    f'aria-selected="{str(slug == "python").lower()}">{label}</button>')
        note = ("Inspect the build without launching it." if slug == "node"
                else "Verify the updated count and marker.")
        script = escape(setup + "\n\n" + blocks[label])
        commands.append(f'<section role="tabpanel" id="panel-{slug}" aria-labelledby="tab-{slug}">'
                        f'<pre><code>{script}</code></pre>'
                        f'<p>{note} <a href="{slug}.html">View {label} source {ARROW}</a></p></section>')
    version = tomllib.loads(read("Cargo.toml"))["package"]["version"]
    body = render("home.html", geometry=button, tabs="".join(tabs), commands="".join(commands), version=version)
    return page("index", "appsim — Run iOS apps on your Mac",
                "Run trusted arm64 iOS Simulator builds on Apple silicon. Inspect UI, send input and verify changes with a standalone Rust engine.", body)


def nav(current):
    section = "examples" if current in SOURCES else current
    selected = CURRENT if section == current else ' aria-current="location"'
    result = []
    for name, pages in NAV.items():
        opened = " open" if section in pages else ""
        result.append(f'<details{opened}><summary>{escape(name)}'
                      '<svg class="icon" aria-hidden="true"><use href="#down"/></svg></summary>')
        for slug in pages:
            active = selected if slug == section else ""
            result.append(f'<a href="{slug}.html"{active}>{escape(PAGES[slug][0])}</a>')
        result.append("</details>")
    return "".join(result)


def article(slug, title, path, index):
    content = read(path)
    if slug in SOURCES:
        filename = posixpath.basename(path)
        markup = (f'<h1 id="source">{filename}</h1><p>{title} · '
                  f'<a href="examples.html">Examples and instructions</a></p>'
                  f'<pre class="source"><code>{escape(content.rstrip())}</code></pre>')
    elif slug == "license":
        notice = escape(read(OVERLAY + "NOTICE"))
        markup = (f'<h1 id="license">{title}</h1><p>appsim is licensed under Apache 2.0.</p>'
                  f'<h2 id="notice">Notice</h2><pre class="legal">{notice}</pre>'
                  f'<h2 id="fonts">Fonts</h2><p>Geist and Fraunces are distributed under the SIL Open Font License. '
                  f'<a href="assets/fonts/LICENSE-geist.txt">Geist license</a> · '
                  f'<a href="assets/fonts/LICENSE-fraunces.txt">Fraunces license</a></p>'
                  f'<h2 id="apache">Apache License 2.0</h2><pre class="legal">{escape(content)}</pre>')
    else:
        markup = markdown(path, content)
    headings = list(HEADING.finditer(markup))
    if not headings or headings[0][1] != "1":
        raise ValueError(f"No document title in {path}")
    toc = []
    for i, head in enumerate(headings):
        label = plain(head[3])
        url = f"{slug}.html" + (f"#{head[2]}" if i else "")
        if i:
            toc.append(f'<a class="level{head[1]}" href="#{head[2]}">{escape(label)}</a>')
        end = headings[i+1].start() if i+1 < len(headings) else len(markup)
        text = plain(markup[head.end():end])
        if not i:
            description = textwrap.shorten(text, width=180, placeholder="…")
        # Source listings and legal terms add noise to guide searches.
        terms = text[:110] if slug in SOURCES or slug == "license" else text
        index.append([title, label, url, terms])
    markup = markup.replace("<table>", '<div class="table-wrap" tabindex="0"><table>').replace("</table>", "</table></div>")
    markup = HEADING.sub(lambda m: m[0] if m[1] == "1" else
                         m[0].replace("</h", f'<a class="anchor" href="#{m[2]}" aria-label="Link to {escape(plain(m[3]))}">#</a></h'), markup)
    this = slug if slug in PAGES else "examples"
    order = [slug for pages in NAV.values() for slug in pages]
    pos = order.index(this)
    prev_link = (f'<a href="{order[pos-1]}.html">{ARROW} {PAGES[order[pos-1]][0]}</a>'
                 if pos else "<span></span>")
    next_link = (f'<a href="{order[pos+1]}.html">{PAGES[order[pos+1]][0]} {ARROW}</a>'
                 if pos < len(order)-1 else "")
    if slug in SOURCES:
        prev_link = f'<a href="examples.html">{ARROW} Examples</a>'
        next_link = ""
    contents = f'<aside aria-label="On this page"><h2>On this page</h2>{"".join(toc)}</aside>' if toc else ""
    body = f"""<div class="doc-layout wrap">
      <button class="jump js" aria-expanded="false" aria-controls="guides">Browse documentation
        <svg class="icon"><use href="#down"/></svg></button>
      <nav id="guides" aria-label="Documentation">{nav(slug)}</nav>
      <main id="main"><article>{markup}</article>
        <nav class="pager" aria-label="Adjacent pages">{prev_link}{next_link}</nav>
      </main>{contents}
    </div>"""
    return page(slug, f"{title} · appsim", description, body)


def build():
    search = []
    files = {"index.html": home().encode()}
    for slug, (title, path) in (PAGES | SOURCES).items():
        files[f"{slug}.html"] = article(slug, title, path, search).encode()
    files["assets/search.js"] = ("window.appsimDocs=" + json.dumps(search, ensure_ascii=False) + ";\n").encode()
    for name in ASSETS:
        asset = SITE / "assets" / name
        if asset.resolve() != asset:
            raise ValueError(f"Unexpected asset symlink: {name}")
        files[f"assets/{name}"] = asset.read_bytes()
    if OUT.resolve() != OUT:
        raise ValueError("Refusing to write through a symlink")
    for entry in OUT.rglob("*"):
        if entry.is_symlink() or (not entry.is_dir() and entry.relative_to(OUT).as_posix() not in files):
            raise ValueError(f"Unexpected file in the site output: {entry}")
    for name, data in files.items():
        destination = OUT / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(data)
    print(f"Built {len(PAGES) + len(SOURCES) + 1} pages and {len(search)} search entries in {OUT}")


if __name__ == "__main__":
    build()
