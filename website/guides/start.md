# Run your first app

Start with a small UIKit counter on an Apple silicon Mac. You’ll see what the engine runs, change a value, then check the same behavior from a script.

## What you need

- The [appsim source checkout](https://github.com/ailtonvivaz/appsim), full Xcode with the iOS Simulator and Mac Catalyst SDKs, and Rust with Cargo. The preview was tested on macOS 27.3 with Xcode 27.3.
- Python 3 for the final check. Prefer Swift, Rust or Node.js? See [client examples](examples.html).
- A trusted build and disposable data. The engine **runs native code on your Mac**. Review [security](security.html) before trying a different app.

## Build and launch

Run these commands from the root of the source checkout. The first build may fetch dependencies. The final command starts the app offline in the local viewer.

```sh
cargo build --locked --release --bin appsim
bash fixtures/Counter/build.sh swift-uikit
bash viewer/build.sh
target/release/appsim run build/fixtures/swift-uikit/Counter.app \
  --offline --viewer "$PWD/build/viewer/appsim-viewer"
```

Click the increment button. The value should change from **0 to 1** and the marker should turn **green**. Press **⌘S** to save the app image. Close the window to stop the run and dispose of its copy. [Viewer controls](viewer.html) cover rotation, text entry, inspection and recording.

## Check the result in code

Run the same counter in a fresh instance. This example uses the standard library and the default network policy.

```sh
python3 examples/counter.py target/release/appsim build/fixtures/swift-uikit/Counter.app
```

The [Python client](python.html) looks up the button by accessibility ID, taps it once, reads the updated value and checks the marker color in the PNG. It confirms cleanup after the app exits. If the button accepts the tap and the count stays at zero, the check fails.

## Bring your own build

Use an **arm64 iOS Simulator** `.app`. Keep your usual simulator build target. Replace the example path below with your bundle.

```sh
target/release/appsim run /path/to/Example.app \
  --offline --viewer "$PWD/build/viewer/appsim-viewer"
```

appsim makes a private copy, adapts supported binaries to Mac Catalyst and signs the copy locally. No changes to the original bundle or its project are needed. UI details can differ from iOS. Check the [compatibility guide](features.html#compatibility) before relying on a screen.

## Common first-run issues

| Symptom | What to check |
| --- | --- |
| The build is rejected | Check the architecture and simulator platform with the [Node.js example](examples.html#nodejs). Device binaries and App Store downloads are outside this preview. |
| No viewer opens | Run the viewer build above and pass its absolute path. A packaged CLI finds its sibling viewer automatically. |
| Content never loads | The command uses `--offline`. For an isolated server on your Mac, configure the app to use its loopback endpoint and add `--allow-loopback 9000` with the correct port. |
| The screen is ready but a button is missing | Wait for the app’s content. Interactive health can precede the data, and a partial tree can omit elements. |

## Where to go next

[Choose a testing tool](tools.html), [try another display profile](extended-profiles.html) or [compare a screen with iOS](appearance.html#comparing-against-ios). You can also [connect an independent client](integration.html). For a desktop workflow, [explore Trail](https://gettrail.dev). Its appsim integration is in development.
