# appsim

Run an iOS app on your Mac without booting a simulator. Give each test its own copy, tap a control, read the accessibility tree and check the pixels that changed.

**[0.1.0 developer preview](https://github.com/ailtonvivaz/appsim/releases/tag/v0.1.0)** · [Quick start](#quick-start) · [Headless tests](#run-the-same-test-without-a-window) · [Documentation](docs/rust-foundation/README.md) · [Client protocol](docs/rust-foundation/protocol.md) · [Rendering limits](docs/rust-foundation/visual.md) · [Contributing](CONTRIBUTING.md)

Use the included viewer to interact with an app, or [connect a test runner, IDE or agent](docs/integration.md) through a child process. Each instance has its own data and controls. You can stream H.264 video, adjust the frame rate and drive multiple copies independently.

## Quick start

Use an Apple silicon Mac with Xcode, the iOS Simulator SDK and a current Rust toolchain. The preview was tested on macOS 27.3 with Xcode 27.3 and Rust 1.96.1. Start with the included UIKit app or use a trusted **arm64 iOS Simulator** build.

Clone the project or extract the source archive from the release.

```sh
git clone https://github.com/ailtonvivaz/appsim.git
cd appsim
```

From the source directory, build the engine, sample app and viewer.

```sh
cargo build --locked --release --bin appsim
bash fixtures/Counter/build.sh swift-uikit
bash viewer/build.sh
target/release/appsim run build/fixtures/swift-uikit/Counter.app \
  --offline --viewer "$PWD/build/viewer/appsim-viewer"
```

Click the counter. The number should change from 0 to 1 and the marker should turn green. Press ⌘S to save a screenshot. Close the window to stop the instance and dispose of the copy. The bundled [viewer](viewer/README.md) is a local inspection tool for engine development.

To try your own build, replace the last command with this one. No app source changes are required.

```sh
target/release/appsim run /path/to/Example.app \
  --offline --viewer "$PWD/build/viewer/appsim-viewer"
```

## Run the same test without a window

The standalone Python 3 client finds the counter by accessibility identifier. It checks the new value **and** decodes the screenshot to verify the marker. An accepted tap alone cannot pass the test.

```sh
python3 examples/counter.py target/release/appsim build/fixtures/swift-uikit/Counter.app
```

Try the same flow in [Rust](examples/counter.rs) or [Swift](examples/counter.swift), or inspect a build with [Node.js](examples/inspect.mjs). The [integration guide](docs/integration.md) covers ownership, recovery and how to keep video separate from input.

| Try next | Where to start |
| --- | --- |
| Run the counter in SwiftUI or Objective-C | [Sample apps and build commands](docs/rust-foundation/README.md#why-several-small-apps) |
| Check a WebKit checkout with a simulated payment and a native return | [Local checkout](docs/rust-foundation/README.md#local-pix-checkout) |
| Read the UI, send input or stream H.264 | [Client protocol](docs/rust-foundation/protocol.md) |
| Check biometrics, notifications, time zones, motion or Bluetooth | [Opt-in tools and sample apps](docs/rust-foundation/tools.md) |
| Inspect local HTTP, app data or stalled UI | [Choose the right observation](docs/rust-foundation/tools.md#choose-a-capability) |
| Reload a React Native development build and inspect one JS target | [Metro and local inspector](docs/rust-foundation/metro.md) |
| Listen to supported app output in a recording | [Audio and video example](docs/rust-foundation/audio-output.md) |
| Navigate focus and verify an accessible action | [Silent reader](docs/rust-foundation/reader.md) |
| Compare a capture with iOS Simulator | [Rendering limits and measurement](docs/rust-foundation/visual.md) |
| Help another app run | [Contribute a reproduction](CONTRIBUTING.md) |

## What runs on your Mac

appsim prepares a private copy of the simulator bundle, adapts it to Mac Catalyst and signs it locally. The original stays unchanged. Rust manages the instance and its lifetime. A native agent inside the copy observes the app and delivers input.

Use trusted builds and disposable data. An app can access the network by default. The local restrictions do not provide a security boundary for untrusted code. See [security and reporting](SECURITY.md).

Some UIKit and SwiftUI behavior depends on the host OS. Typography, separators, glass effects and system UI can differ. React Native support is experimental. Confirm platform-specific behavior on iOS Simulator or a device. Store downloads, physical device control and complete system emulation are outside this preview.

## Distribution

The initial 0.1.0 release contains source. See the [release guide](RELEASING.md) for the signed build workflow and Homebrew availability.

## License

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attribution.
