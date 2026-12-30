# Build, run and test appsim

This implementation runs a trusted arm64 iOS Simulator build as a restricted Mac Catalyst process on an Apple silicon Mac. It creates a private copy, converts supported Mach-O images, signs them locally, and supervises each run. It does not boot an iOS Simulator. Network access may persist. Use disposable data and only run builds you trust.

The [wire contract](protocol.md) covers lifetime, control, permissions and recovery. The [tool guide](tools.md) covers opt-in observations, simulations and their limits. See the [visual guide](visual.md) for capture boundaries and known rendering differences.

## Check the optional tools

Run `bash scripts/check.sh tools` on Apple silicon with the Simulator and Mac Catalyst SDKs available. It builds the engine, reader example and small apps for the [generation-local tools](tools.md). It tests combined launches, access checks, retained data, instance time, synthetic inputs, local network observations, recordings and cleanup. It uses a local HTTP listener for the network fixture. No booted device is required.

For a faster iteration, build the fixture named by a guide, then run its test with `APPSIM_CLI` set to the absolute path of your trusted engine. Use a different temporary data root for every test. The [optional Metro suite](metro.md) uses separate React Native dependencies and an isolated local server.

## Interactive launch

Build the viewer next to the evaluation CLI, or pass its absolute path. From the repository root on an Apple silicon Mac with the macOS and iOS SDKs installed, run

```sh
cargo build --locked --release --bin appsim
bash viewer/build.sh
bash fixtures/Counter/build.sh swift-uikit
target/release/appsim run build/fixtures/swift-uikit/Counter.app \
  --offline --viewer "$PWD/build/viewer/appsim-viewer"
```

The packaged CLI finds its sibling viewer automatically. Use `--profile iphone-15-pro` for 393 × 852 points or the default `iphone-17-pro` for 402 × 874. See the [additional phone and tablet profiles](extended-profiles.md) for `iphone-compact`, `iphone-large` and `ipad-11`. Select `--language pt-BR` or `--language en-US` to request a language and region. The viewer accepts clicks, continuous drags, scroll events and typing. Option-click inspects the public control under the cursor without sending input. Press ⌘T to inspect the instance, ⌘S for a PNG or ⇧⌘R to start and stop a silent MOV recording. Exports contain the app at the active stream scale. The temporary highlight and simulated phone frame stay in the window. Use ⌘R to rotate when the app supports both axes, ⌘B to see the whole image without the frame and ⌘I to toggle the simulated status indicators. See the [viewer controls](../../viewer/README.md) and [visual fidelity limits](visual.md).

To read app accessibility announcements, add `--capture-announcements` and open **Device → Instance Tools → Announcements** in the viewer. The [read protocol](protocol.md#accessibility-announcements) describes the lifetime and sensitivity of posted text. The observation cannot confirm what was spoken.

`--synthetic-camera` supplies PNG or generated imagery to a compatible app. `--synthetic-microphone` supplies [WAV, silence or a generated signal](protocol.md#synthetic-microphone) to compatible audio recorders. The two options are independent. Enable `--console-level info` to observe bounded, redacted output events. These capabilities are disabled by default. See the [capture interface](protocol.md#synthetic-capture) and [output rules](protocol.md#output-events).

Each run is temporary. Close the viewer or press Ctrl+C to stop the app and dispose of the copy. For an unattended check, use `--no-viewer --duration 10`. Duration starts at UI readiness, which can precede initial data loading. To retain data across launches, use the [management API](protocol.md).

The interactive owner renews every eight seconds. During a brief registry conflict it retries a read or a reservation for up to two seconds. It queries an uncertain operation before proceeding. Only a confirmed cancellation permits a new attempt at renewal or disposal. Cleanup has its own twelve-second budget. An unconfirmed cleanup is reported as a failure.

Network access is enabled unless you request `--offline`. To exercise a trusted build configured to use an isolated local test server, add `--offline --allow-loopback 9000` and substitute the server's port. This allows one TCP loopback port in the launched process and installs a [WebKit request policy](protocol.md#environment-options) for the same port. Configure endpoints in your own test build. Keep credentials, application binaries and test-server responses out of version control.

## First run with independent clients

Start at the repository root. Building the engine requires Rust with Cargo, the macOS and Mac Catalyst SDKs, Clang, and the system SQLite library. The native fixture also uses the iOS Simulator SDK and Swift compiler. Install the Rust dependencies identified by `Cargo.lock` first. Append `--offline` to Cargo commands for a populated dependency cache.

```sh
cargo build --locked --release --bin appsim
bash fixtures/Counter/build.sh
cargo build --locked --release --no-default-features --example counter
mkdir -p build
export APPSIM_RUST_ROOT="$(mktemp -d "$PWD/build/local.XXXXXXXX")"
target/release/examples/counter target/release/appsim build/fixtures/swift-uikit/Counter.app
python3 examples/counter.py target/release/appsim build/fixtures/swift-uikit/Counter.app
```

Each client runs independently. It inspects the build, obtains an operation ticket, starts a fresh named instance, renews the lease and negotiates control. Both clients require a counter change from zero to one **and** a red marker that becomes green in a decoded PNG. They confirm the retained state after exit, dispose, reconcile twice and verify the source identity again. Set `APPSIM_VERIFY_LEASE=1` for a fresh UI probe after the original 30-second lease has elapsed. The Python example uses the standard library. The Rust example links the client with the default engine feature disabled. Python is unnecessary for the Rust client and engine.

The selected state directory must be absolute, private to the current user and outside the input bundle. Use a fresh directory for each test campaign. A successful disposal leaves bounded receipts, tombstones and empty lock files in this root. Retain the root while investigating uncertain outcomes. The clients that drive an instance must retain their own credentials and tickets securely. Do not log them or put them in command arguments.

## Read a screen while streaming

The Rust client keeps video on a separate bridge. Open one with the same authenticated control handle that reads the accessibility tree. This example uses an observer. The owner must keep renewing the run independently.

```rust
use appsim::{Control, Result, TreeUpdate};
use std::time::Duration;

fn observe(control: &mut Control) -> Result<()> {
    let mut tree = control.tree()?;
    let mut video = control.video(30, 3)?;
    if let Some(frame) = video.next_frame(Duration::from_secs(2))? {
        // Feed frame.bytes to an H.264 Annex B decoder before the next read.
        assert!(frame.keyframe);
    }
    if let TreeUpdate::Full { tree: next, .. } = control.tree_since(&tree)? {
        tree = next;
    }
    // A partial observation cannot establish a complete view of the screen.
    println!("Observed {} nodes, partial coverage = {}", tree.nodes.len(), tree.partial);
    Ok(())
}
```

`video.info()` describes the initial stream. After rotation, consume new parameter sets and query `control.surface()` again. `next_frame` borrows the current frame until the next read. A quiet display may produce `Ok(None)`. EOF or a framing error requires a new subscription. Dropping the handle closes only its bridge. The SDK never records video. See the [live observation checks](../../tests/features/observations.rs).

## Why several small apps?

Swift with UIKit is the default. Each framework uses the same accessible control identifiers, expected effects and marker check. An input receipt alone cannot establish success. The same visible state can have different accessibility flags or appear a frame later in another framework.

| Build mode | Runtime | What the case isolates |
| --- | --- | --- |
| `swift-uikit` | Swift, UIKit | Ordinary screen, enabled and disabled controls, occlusion, secure content, screen capture |
| `swiftui` | Swift, SwiftUI hosted in a UIKit scene | Declarative state, accessibility updates, overlays and rendering timing |
| `normal` | Objective-C, UIKit | Low-level baseline, preferences, simulated keychain, lifecycle faults and stress measurements |
| `inert` | Objective-C, UIKit | Deliberate failure of the expected increment in both clients |
| `animated`, `delayed`, `no-surface`, `stall-on-start` | Objective-C, UIKit | Animation, delayed readiness, missing surface and blocked main thread |
| `exit-on-start`, `signal-on-start`, `exit-on-tap`, `ignore-stop`, `probe` | Objective-C, UIKit | Exit receipts, uncertain input, escalation, isolated sentinels and denied child creation |
| `redaction` | Objective-C, UIKit | Invalid input, an injected exception and a check for inherited environment data |
| `react-native` | React Native with Hermes | JavaScript-driven state, native accessibility and conversion of nested frameworks |
| `react-form-accessory` | React Native with Hermes | A custom input accessory and the framework's standard numeric toolbar |
| `react-form` | React Native with Hermes | Native maximum length, secure code entry, decimal keys, selection and multiline emoji |
| `tabs` | Objective-C, UIKit | Tab and icon hit regions, active content insets and selection across rotations |
| `visual-profile` | Swift, UIKit | Screen traits, navigation, semantic fonts, capture scale and rotation |
| Input | Swift, UIKit | Focus, touch keyboard, multi-contact gestures and partial input, keyboard tracking and notifications |
| Overlap | SwiftUI | Gesture coordinates, overlapping tiles, scrolling and empty margins |
| DisplayAccess | Swift with UIKit and SwiftUI | Status notifications, dynamic traits and independent rendered markers for four accessibility settings |
| VisualMotion | Objective-C, UIKit | Continuously changing pixels on a stationary accessibility tree and a finite animation with a known final frame |
| Adjustable | Objective-C, UIKit | Direct and virtual adjustments, stale targets, callback counts, bounds and touch isolation |
| AccessibilityStatus | Objective-C, UIKit | Eight app-visible status signals, observed transitions, conditional controls and independent color markers |
| Counter (labels) | Objective-C, UIKit | Line height, Auto Layout baselines and rendered ink in stacked and fixed-height labels |
| ActionRows | SwiftUI | Field baselines, centered buttons, app offsets and automatic or explicit toolbar treatments |
| ColorRoles | SwiftUI, UIKit | Semantic foreground and fill levels, literal colors, separators and a stock stepper across appearance changes |
| LineRows | SwiftUI | Two and three lines of body text, section headers and footers, fixed frames, custom insets and expansion |
| FormRows | SwiftUI | Labeled and standalone controls, row insets, fixed and minimum heights, two lines and hit regions |
| InitialControls | SwiftUI | Slider track positions on launch and after a binding change, with a switch and stepper present |
| ValueControls | SwiftUI | Stepper limits, wheel and segment selection, calendar, secure editing and tabs at launch |
| ClippedTargets | Objective-C, UIKit | Scrolled rows, nested clipping, virtual elements and hits inside exposed strips |
| ScrollSettle | Objective-C, UIKit | Scroll deceleration, stale revisions, edge bounce and independent readiness of a fixed control |
| KeyboardTraits | Objective-C, UIKit | Automatic return key, sentence capitalization, Caps Lock, focus and secure fields |
| KeyboardAccessory | Objective-C, UIKit | App-owned controls, direct focus changes, live resizing and keyboard guide alignment |
| ModalKeyboard | Objective-C, UIKit | Active keyboard access in a modal, custom input views and unrelated hidden controls |
| ScrollInput | Objective-C, UIKit | Navigation bars, automatic insets, keyboard-driven scrolling and visibility of the focused editor |
| Presentation | Objective-C, UIKit | Phone alerts, sheets, context menus, date pickers and isolated sharing |
| Transitions | Objective-C, UIKit | Modal and navigation transitions, interactive dismissal, cancellation and a measured position strip |
| Microphone | Objective-C, UIKit, AVFoundation | [Generated mono input](protocol.md#synthetic-microphone), live meters, grant revocation and private WAV output |
| Camera | Objective-C, UIKit, AVFoundation | Offline preview, lens changes, rotation, mirroring, JPEG delivery and QR scanning |
| Announcements | Swift, UIKit and SwiftUI | Posted text, opt-in, duplicate events, cursors, overflow, expiry and isolation |
| Console | Objective-C, UIKit | Opt-in output classification, redaction, retention and per-instance event streams |
| Keyboard | SwiftUI | Focused field and a sibling that ignores keyboard insets during rotation |
| StatusBar | Swift, UIKit | Independent visibility and foreground preferences, an overlay window, rotation and the untouched pixels under the viewer decoration |
| Editing | Objective-C, UIKit | [Selection and local clipboard](protocol.md#editing-keys), masked and secure input, Return and word capitalization |
| Fill | Objective-C, UIKit | [Whole-field replacement and clearing](protocol.md#replacing-text), vetoes, composition and changes of focus during selection |
| Simulation and Prompt | Objective-C, UIKit | Simulated permission, location, links, clipboard and localized system prompts |
| LaunchURL | Swift, UIKit and SwiftUI | Initial scene URL, warm delivery, exact encoding, replay and restart without a URL |
| Accessibility | Objective-C, UIKit | Identified containers, grouped controls, point inspection, ambiguous virtual leaves, secure fields and a sparse virtual list |
| SymbolRows | Swift, SwiftUI | Plain and symbol rows, wrapped text, control taps, phone identity, symbol resolution and alignment |
| Heartbeat | Swift, SwiftUI | Scene-phase timer, background pause, resume, stop and reset with an independent process clock |
| TargetWait | Objective-C, UIKit | Duplicate controls, a late moving button, early touches and a continuously changing counter |
| Location and PermissionReturn | Objective-C, UIKit | One-shot and continuous fixes, cancellation and a permission change while in the background |
| Network | Objective-C, Foundation | Direct sockets, URL session tasks and isolated loopback listeners |
| Lifecycle | Swift, UIKit, SwiftUI and optional React Native | Simulated delegate calls and foreground/background events |
| Web | Objective-C, WebKit | A local document, restricted inspection and a confirmed native tap |
| Checkout | Swift, UIKit, WebKit | Local Pix form, HTTP redirect, native taps and return validation |

Run `tests/launch_url_legacy.py` separately only to check whether the host permits a plain app-delegate launch without a scene. A host may terminate that baseline before a window exists. The standard suite verifies that a URL request for a bundle without a scene manifest is rejected before admission.

A product sample can provide a second, end-to-end comparison. Keep it outside the required test inputs. Reproduce a failure on the smallest relevant fixture before assigning it to the engine or framework.

### Local Pix checkout

Build the [Swift app](../../fixtures/Checkout/Checkout.swift) and use the
[example runner](../../examples/pix_checkout.py) from the repository root.
Use the matching package from the [smoke test](#package-smoke-test).
The example accepts `--cli` or `APPSIM_CLI` for another packaged engine.

```sh
bash fixtures/Checkout/build.sh
export APPSIM_CLI="$package/bin/appsim"
python3 examples/pix_checkout.py
python3 examples/pix_checkout.py --offline
```

Select **Abrir Pix** and choose approval, cancellation or expiry. Start the
example again for a fresh fictitious order. Each run creates an ephemeral
IPv4 loopback server and a temporary input copy. The regular run uses the
engine's default network policy. The fixture targets only its local server.
The offline run requests the one-port exception. Both use a nonpersistent
WebKit data store. Neither run uses a bank, a real account or a payment
credential.

The initial form posts from an HTML string with the local origin as its
base URL. The server sends a 302 to the checkout. A button posts a decision
and the page polls for a return URL. The app intercepts it, checks the
origin, order reference and matching status fields, then displays the
result. The [test](../../tests/checkout.py) observes a painted button,
sends one touch and checks the server history and native result. It also
rejects a return for another order. Approval, cancellation and expiry
must all work with the one-port exception. A separate case directs
the form at another listener and requires both servers to stay idle.

## Local verification

Build the remaining native fixtures once. Each mode uses its own output directory. Never rebuild a fixture in place while another test is using it.

```sh
for mode in normal inert animated delayed no-surface stall-on-start exit-on-start signal-on-start exit-on-tap ignore-stop probe redaction swiftui swift-uikit visual-profile keychain tabs labels
do
  bash fixtures/Counter/build.sh "$mode"
done
for fixture in Input Keyboard KeyboardTraits KeyboardAccessory Overlap FormRows LineRows ActionRows ColorRoles InitialControls ValueControls DisplayAccess AccessibilityStatus Adjustable VisualMotion ModalKeyboard ScrollInput ScrollSettle ClippedTargets Camera Microphone Announcements Console Presentation Transitions Simulation Prompt Lifecycle Network Web Checkout Location PermissionReturn Editing Fill StatusBar LaunchURL Accessibility Heartbeat SymbolRows TargetWait
do
  bash "fixtures/$fixture/build.sh" || exit 1
done
bash viewer/build.sh
build/viewer/appsim-viewer --self-test
cargo fmt --all -- --check
cargo clippy --locked --all-targets --all-features -- -D warnings
cargo clippy --locked --all-targets --no-default-features -- -D warnings
cargo test --locked --no-default-features --lib
cargo test --locked
cargo build --locked --features test-hooks --target-dir build/fault-target
APPSIM_CLI="$PWD/build/fault-target/debug/appsim" python3 tests/faults.py
APPSIM_CLI="$PWD/build/fault-target/debug/appsim" python3 tests/handoff.py
for suite in storage_admission storage_publication endpoint_identity reconcile_commit run_disposal renew_guard clone_identity expired_tickets fresh_recovery late_receipt missing_identity retired_owner spawn_receipt traffic_limits encoder_timeout
do
  APPSIM_CLI="$PWD/build/fault-target/debug/appsim" python3 "tests/$suite.py" || exit 1
done
APPSIM_CLI="$PWD/build/fault-target/debug/appsim" cargo test --locked --no-default-features --features test-hooks --test sdk paused:: -- --ignored --test-threads=1
export APPSIM_CLI="$PWD/target/release/appsim"
cargo test --locked --no-default-features --test sdk -- --ignored --test-threads=1
cargo test --locked --no-default-features --test sdk_features --test sdk_live -- --ignored --test-threads=1
for suite in protocol rejected_peer lifecycle management_capacity continuity revisions data disposal_commit migration fidelity accessibility hit_test overlap value_controls display_access accessibility_status adjustable leases run_cli interaction keyboard_traits key_preview key_variants key_hold dial_pad pointer editing selection fill read_deadline keyboard keyboard_accessory modal_keyboard scroll_input scroll_settle clipped_targets presentation transitions camera camera_extended microphone microphone_wave announcements console_events simulation launch_url locations location_service permission_return permission_persistence network traffic web_content web_policy checkout app_lifecycle notifications visual_profile status_bar prompt_locale profiles orientations viewer viewer_panel viewer_clicks viewer_inspection viewer_permissions heartbeat keychain tab_layout label_layout line_rows action_rows color_roles
do
  python3 "tests/$suite.py" || exit 1
done
```

Run the tests from a local account that can create Unix sockets, inspect its own child processes, apply the launch sandbox and execute the signed fixtures. Fault injection exists only in debug builds with `test-hooks`. The SDK fault suite uses Python as an external process observer. The Rust client itself needs only the packaged engine. The tests use disposable roots and deliberately interrupt their own children. The H.264 decode check needs `ffmpeg`. React Native and decoder checks report a skip if their inputs are absent. A skip is a gap in the evidence.

To check embedded local documents independently, build the [WebKit fixture](../../fixtures/Web/main.m) and run the [web suite](../../tests/web_content.py). The two offline cases load the same in-memory document with and without an exception for a reserved loopback port. A navigation delegate reports main content process termination independently of the inspection API. The case with a port must remain interactive. Only the case without a port can skip after checking that the terminated document exposes no web nodes. A blank view or an expired wait is insufficient evidence of termination. A passing interaction requires a native tap, a changed label and changed pixels. The [resource tests](../../tests/web_policy.py) run the same page against two loopback listeners. In a regular launch, both receive requests. With the one-port exception the page still loads, but the second listener must receive zero connections, even after the app removes its own content rules. Use the [network suite](../../tests/network.py) to check direct socket access separately.

The [handoff suite](../../tests/handoff.py) verifies process identity before every signal and observes exits before recovery. It tests both lifecycle processes dying together, a suspended parent with a dead supervisor, buffered authorization, both sides of image replacement and a blocked main queue. The native [record tests](../../tests/parent_guard.c) check independent clocks, fragmented records and delayed reads on socket pairs. The [Rust ownership check](../../tests/owners/lifetime.rs) interrupts two client processes and waits for real lease expiry. The SDK [disposal test](../../tests/paused/disposal.rs) interrupts both a request and its recovery before starting two independent reconcilers. Each live fault sequence keeps another instance as a control.

The [native screenshot sheet test](../../tests/viewer_panel.py) opens an invisible sheet, cancels it and checks that the directory stays empty. For the visible check, run `python3 tests/viewer_panel.py --confirm` with the same `APPSIM_CLI` environment. Choose Save within 45 seconds and keep the proposed folder and file name. The helper permits only a new `Screenshot.png` in its own empty temporary directory. An independent observer checks the full PNG digest, the test checks owner, mode and a decoded marker pixel, and the temporary directory is removed. Both tests use the offline Swift fixture.

The [viewer interaction checks](../../tests/viewer_clicks.py) send local events directly to an offscreen view connected to live fixtures. Check the exact number of receipts and the visible result of each click, drag and edit. A stale click, immediate typing and a reconnect must never route dependent text to the previous field.

### Optional React Native fixtures

The form reuses the counter runtime and the local JavaScript packages. Build the counter first. The form records only the length of the protected field. Its public fields expose accepted values through native change callbacks.

The JavaScript and delegate are owned test inputs. Supply a local CocoaPods cache containing matching simulator slices for React-Core-prebuilt and ReactNativeDependencies 0.88.1, and hermes-engine 260318099.0.5. Use `APPSIM_PODS_CACHE` to select a cache with the `Specs/External` and `External` directories. The script verifies the pod versions. Use a local Node installation and the development dependencies in the fixture manifest.

```sh
mkdir -p build/react-counter
cp fixtures/ReactCounter/package.json build/react-counter/
npm install --prefix build/react-counter --ignore-scripts
bash fixtures/ReactCounter/build.sh
python3 tests/fidelity.py Fidelity.test_react_native
bash fixtures/ReactCounter/build-form.sh
bash fixtures/ReactCounter/build-form.sh accessory
python3 tests/react_form.py
```

Metro generates a local bundle. No running Metro server, external application source, device or account is required. These development dependencies are excluded from the engine package.

### Load studies

```sh
python3 tests/study.py --instances 4 --cycles 1000 --effects 1000
python3 tests/study.py --fixture swift-uikit --instances 4 --cycles 1000 --effects 1000
python3 tests/study.py --instances 16 --effects 1000
python3 tests/study.py --instances 16 --effects 3000
python3 tests/study.py --fixture swift-uikit --instances 16 --cycles 1000 --effects 3000
python3 tests/soak.py --seconds 600 --interval 30
python3 tests/media_study.py --seconds 300 --interval 0.5 --fps 30 --rotate
```

The study exercises the Rust engine in disposable roots. The 16-instance case launches in batches of up to four and then drives all 16 concurrently. It requires enough free memory for the apps and their helpers. Keep the exact executable and fixture fixed for each study.

The [continuous study](../../tests/soak.py) keeps one offline Swift instance and renews its lease every eight seconds. At each sample and at the end, an owner exercises one increment and one ineffective control. A separate reader verifies both effects. Approximately every five minutes and at the end, a new viewer decodes a keyframe and verifies a full PNG in memory. The reader reconnects independently. Use `--seconds 86400` for the full day target. The test does not inhibit host sleep or restart an expired instance. An interruption fails the run.

Measurements cover the app, parent and supervisor. They exclude the short-lived clients. Action time includes the initial read, reservation, dispatch and independent observation. Media time includes viewer startup, negotiation, a decoded frame and a verified PNG. The study prints aggregate JSON at startup, every fifteen minutes and before and after cleanup. A passing run requires a zero exit and a final line with `cleanup` equal to `verified`. A failed run reports its phase, completed sample counts and any independently observed counter value. A fresh reader has three seconds to probe for recovery. Cleanup is verified separately and a recovered read never converts a failure to success.

The [media study](../../tests/media_study.py) measures one continuous H.264 connection at 3×. It requires `ffprobe` on the test host to verify keyframes in memory. A driver alternates effective and ineffective taps. An observer compares each conditional tree to a full read. The owner renews independently. With `--rotate`, the study changes orientation twice without replacing the stream. It checks the same process identities and verifies disposal. It retains no media.

Action time here includes reservation, dispatch, a conditional read and a full read. Arrival gaps cover complete frames at the client and include static periods. The requested rate is a ceiling. These measurements do not establish input-to-display latency or count frames dropped by the encoder. Every five minutes the study reports progress to standard error. On failure it records the last known geometry and tries a fresh observation and a receipt lookup before cleanup. The final successful report remains a single JSON line on standard output.

### Package smoke test

```sh
cargo fetch --locked --target aarch64-apple-darwin
python3 tests/package_layout.py
for mode in swift-uikit swiftui normal inert
do
  bash fixtures/Counter/build.sh "$mode" || exit 1
done
cargo build --release --locked --offline --no-default-features --example counter
package="$(python3 scripts/package.py)"
python3 tests/packaged.py "$package" --native-only
```

Omit `--native-only` to include the optional React Native counter after building it. The packager requires cached Cargo dependencies, the Rust standard library notices, and Apple build tools. It writes an inventory, hashes, signed CLI and viewer, licenses, example sources, protocol and viewing guides under the ignored build directory. It never uploads or installs the package. The smoke test copies the package and prebuilt SDK example to an isolated location, empties the tool search path and runs both clients from outside the source tree. Both clients keep one run past its original lease and reject an inert increment. The Python harness blocks audited access to private state and drops the launch and tap replies in an extra run. The external observer checks the package, original fixture bytes, retained locks, receipts and disposal. A clean Mac without developer tools remains a separate qualification step.

### Portable client verification

The package includes the source for the JSON client, the Rust SDK example and the standalone Swift client under `share/appsim/examples`. The installed-copy check compares all three with the source used for that build.

The [portable proof](../../scripts/portable-proof.sh) exercises two separately compiled clients. The Rust example links the client library. The [Swift example](../../examples/counter.swift) uses the public protocol and macOS frameworks. Both launch the counter offline and communicate over pipes. The engine package stays unchanged.

Build the inputs on the development Mac. Use the package produced by the preceding smoke test.

```sh
bash fixtures/Counter/build.sh swift-uikit
bash fixtures/Counter/build.sh inert
cargo build --release --locked --offline --no-default-features --example counter
xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 -warnings-as-errors -O \
  -target arm64-apple-macosx14.0 -framework CoreGraphics -framework ImageIO \
  -file-prefix-map "$PWD=appsim" -file-prefix-map "$HOME=home" \
  examples/counter.swift -o build/portable-swift-counter
APPSIM_CLI="$package/bin/appsim" python3 tests/portable_clients.py
scripts/portable-proof.sh "$package" "$PWD/target/release/examples/counter" \
  "$PWD/build/portable-swift-counter" "$PWD/build/fixtures/swift-uikit/Counter.app" \
  "$PWD/build/fixtures/inert/Counter.app"
```

On a second host, copy the script and its five trusted inputs independently of the source tree. Pass absolute paths in the same order. Compare the printed hashes to the development run. Authentication of those inputs is a prerequisite.

The script needs macOS on Apple silicon, the system shell, filesystem utilities, `shasum`, `plutil`, `codesign` and `sqlite3`. It starts each client from a fresh private directory with an empty tool search path and a missing developer directory. The positive case requires a live observation after the original lease, one tap and a new marker color. The inert case requires an unchanged counter and rejection of the missing effect. A separate observer checks receipts, terminal state, cleanup, unchanged fixtures and package contents. A successful run on a development machine cannot exclude absolute tool paths or dependencies on already installed components. Qualification still requires execution on a clean host and an independent trace of invoked tools.

### Optional cross-build check

Set `APPSIM_PREVIOUS_CLI` to the absolute path of an earlier trusted, compatible engine. Then run the following command with the new package. The test verifies that the binaries differ, uses a fresh counter and changes engines only after verified shutdown. It never uses an existing instance.

```sh
APPSIM_CLI="$package/bin/appsim" APPSIM_PREVIOUS_CLI="$APPSIM_PREVIOUS_CLI" python3 tests/compatibility.py
```
