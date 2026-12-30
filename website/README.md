# appsim documentation

A warm paper background and a trail map frame a single real iOS screen. The typography and trail sign connect the engine to Trail Desktop.

The home page introduces the engine, lets the reader try a saved hike, explains what runs locally and offers paths into the guides, protocol, samples and Trail. The device fades into place, the contour map shifts gently with scrolling and the bookmark replays two measured app states. Reduced motion removes movement.

## Build locally

Use Python 3.11 or newer, Pandoc 3.9 and Node.js for syntax checks. Run these commands from the repository root.

```sh
python3 -B website/build.py
python3 -B website/check.py
python3 -m http.server --bind 127.0.0.1 --directory build/website 8046
```

Open the loopback address printed by the server. The output is static. Only the generated directory should be served. The build reads the public guides and selected source examples. Keep planning notes, machine paths and private test captures outside the site. The Pages workflow publishes only the checked build from main. The demo uses the included sample with synthetic data. It never connects a browser to a live engine.

## Review the preview

- Open the home page and toggle **Save hike** twice. The label, icon and background change together. The button also works with the keyboard.
- Press **⌘K**, **Ctrl+K** or **/** and search for **capture video**. Use the arrow keys and Enter to open the protocol section. Escape closes search.
- Switch between the four counter clients and open their source pages. From **Examples**, follow the links to the silent reader, recording clients and Metro console.
- At a narrow width, use **Tools** to open a scenario. Select **Browse documentation** and confirm its group is expanded. Open another group, visit a guide and check that the current link is visible. Check the display profile table by scrolling it horizontally.
- Confirm the desktop integration status before changing the copy. Review outbound links, privacy and licensing on the generated output separately from the engine archive.

The site builds a fixed catalog of reference guides and examples. The checker compares the guide catalog with the public selection and verifies that the current page is in an open navigation group. Repository links to implementation files become paths in the text. The home page takes its commands from the examples guide and its version from the package manifest. The search index runs in the browser and makes no external requests.

Geist and Fraunces are bundled with their SIL Open Font Licenses. The Trail sign identifies the linked desktop product. The hiking artwork is drawn locally by the example.

## Refresh the replay

On an Apple silicon development Mac with Xcode, build a trusted local engine and the hiking sample.

```sh
cargo build --release --locked --bin appsim
bash website/demo/build.sh
python3 -B website/demo/capture.py target/release/appsim
```

The capture tool runs the app offline, obtains the button frame from the accessibility tree, verifies both transitions and exports two app-only PNGs. Review both images before committing. The device frame and status indicators are part of the page. The Pages artifact contains only generated pages and the approved assets.
