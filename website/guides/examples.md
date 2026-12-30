# Examples

Try the same UIKit app with four independent clients. The first three verify a visible change. Node.js inspects the build without running it. Then try [reading the screen](#walk-the-screen), [recording app audio](#record-a-clip) or [following JavaScript logs](#follow-javascript-logs).

## Prepare the counter

Use the [quickstart requirements](start.html#what-you-need) and run these commands in the source checkout. Stay in the same directory for the examples below.

```sh
cargo build --locked --release --bin appsim
bash fixtures/Counter/build.sh swift-uikit
```

## Python

The [standard library client](python.html) launches the counter with the default network policy. It inspects a new accessibility tree after the tap and decodes a PNG to check the marker independently.

```sh
python3 examples/counter.py target/release/appsim \
  build/fixtures/swift-uikit/Counter.app
```

## Rust

The [Rust client](rust.html) runs the app offline. Disable default features to build the client separately from the engine. The executable still runs as a child process.

```sh
cargo build --locked --release --no-default-features --example counter
target/release/examples/counter target/release/appsim \
  build/fixtures/swift-uikit/Counter.app
```

## Swift

The [Swift client](swift.html) uses system frameworks and the wire protocol. Pass absolute paths to the executable and the counter app.

```sh
xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 -O \
  -target arm64-apple-macosx14.0 -framework CoreGraphics -framework ImageIO \
  examples/counter.swift -o build/portable-swift-counter
build/portable-swift-counter "$PWD/target/release/appsim" \
  "$PWD/build/fixtures/swift-uikit/Counter.app"
```

## Node.js

The [Node.js inspector](node.html) needs no npm packages. It sends a single management request and verifies the response ID, digest, platform and architecture.

```sh
node examples/inspect.mjs target/release/appsim \
  build/fixtures/swift-uikit/Counter.app
```

## Catch a missing effect

Change one variable. Build a counter that accepts a tap but leaves the value at zero. The final command **should fail** with a missing effect. A runner that passes both cases needs a stronger assertion.

```sh
bash fixtures/Counter/build.sh inert
python3 examples/counter.py target/release/appsim \
  build/fixtures/inert/Counter.app
```

## Walk the screen

The [Rust reader](reader-client.html) walks the observed tree, describes each focused element and checks the recipient before a tap. It runs silently. The test compares a button that increments the counter with one that does nothing. A second fixture checks repeated announcements and missed entries.

```sh
cargo build --locked --release --no-default-features --example reader
bash fixtures/Counter/build.sh normal
bash fixtures/Announcements/build.sh
APPSIM_CLI=target/release/appsim python3 -B tests/reader.py
```

Use the [JSON lines example](reader.html#json-lines-example) to connect the same client to a running instance.

## Record a clip

Follow the [audio and video example](audio-output.html#try-the-silent-fixture) to save a short QuickTime movie. The [Python recorder](record-audio.html) pairs H.264 video with audio from a supported app mixer. The [Swift writer](audio-writer.html) aligns both tracks. The sample renders a test tone in memory. The saved movie contains sound.

## Follow JavaScript logs

For a compatible React Native development build, [check the Metro endpoint](metro.html#read-javascript-console-events). The [Node.js console example](metro-logs.html) connects to the inspector for the selected instance. Close that connection and identify the target again after a reload.

## Recreate the hiking demo

The [home page](index.html#demo) replays two app-only PNGs from a real offline run. The browser draws the phone frame and status indicators. The button uses the frame returned by the accessibility tree. The capture process tapped twice, checking the accessible label, frame and background color after each change.

Save [Hike.swift](hike.html), [Landscape.swift](landscape.html) and [Info.plist](plist.html) in the same empty directory. Run the commands below there with Xcode installed and the packaged CLI and viewer on hand. Put the package’s `bin` directory on your `PATH`.

```sh
mkdir -p Hike.app
cp Info.plist Hike.app/
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
  -parse-as-library -o Hike.app/Hike Hike.swift Landscape.swift
codesign -f -s - Hike.app
appsim run Hike.app --offline
```

Select **Save hike**. The bookmark becomes a checkmark and the title changes to **Hike saved**. Select it again to return to the original state. This app uses fictional data drawn locally with UIKit and Core Graphics.

## More scenarios

Try the [SwiftUI and Objective-C counters](build.html#why-several-small-apps), [rotate a tablet layout](extended-profiles.html#reproduce-with-the-sample) or [run a local WebKit checkout](build.html#local-pix-checkout). The [checkout client](checkout.html) uses a temporary loopback server and simulated outcomes. No real purchase takes place.
