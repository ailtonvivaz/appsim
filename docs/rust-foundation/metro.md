# React Native development with Metro

Use a trusted arm64 iOS Simulator build and the project's own Metro server.
The app must choose its development URL, normally through
`RCTBundleURLProvider`. Start Metro on `127.0.0.1` and opt in on each launch.
For a server using port 8081, run

```sh
appsim run ./Example.app --offline --allow-loopback 8081 --metro-port 8081
```

The protocol equivalent adds these fields to the normal launch arguments.

```json
{"offline":true,"loopback_port":8081,"metro_port":8081}
```

The two ports must be identical and nonzero. A loopback proxy cannot share
the grant. The app has one local TCP destination, so a separate API server
on another port is outside this configuration. The engine never starts
Metro, searches for a server or changes the app's saved development settings.
Only use servers you trust to supply executable JavaScript.

## Check the running app

Expect `metro` and `metro_reload` in `hello.commands`, the selected
`hello.metro_port`, a runtime `hello.metro_app_id` and
`hello.fidelity.metro = "react_native_dev_server"`.
These fields describe launch policy. A driver or owner calls `metro` with
`{}` to learn the most recent load state. An observer cannot read it.

| State | Meaning |
| --- | --- |
| `unavailable` | No supported React Native entry point was present at startup. |
| `pending` | No JavaScript load has been confirmed. |
| `bundled` | The app chose a local file, as a release build normally does. |
| `development` | React Native reported a completed load from an HTTP loopback `.bundle` on the selected port with `platform=ios` and `dev=true`. |
| `other` | The load completed with a different or unrecognized source. |
| `reloading` | A native reload was requested. |
| `failed` | React Native reported a load failure. |

This is a report of observed loads. It cannot establish the compiler's
build configuration or current server availability. The app retains its
bundle root, dev flags and file fallback. A bundled app remains usable for
normal UI automation. Enabling Metro cannot turn it into a Debug build.
Custom URL providers and older runtimes may omit the expected notifications.
Use a bounded wait and handle missing capabilities explicitly.

Each completed load advances `revision` within the generation. Only when
`can_reload` is true, reserve a ticket and submit `metro_reload` with
`{"revision":1}`, replacing 1 with the current revision. A successful
`dispatched` receipt acknowledges a process-local React Native reload.
Poll `metro` for a higher revision and confirm the expected UI before
continuing. A stale revision returns `stale_target` on a new request.
Recover an uncertain mutation with its original ticket. This command does
not broadcast a reload to other apps using the same server. It is a full
JavaScript reload and can reset component state.

The Rust SDK exposes `LaunchOptions.tools.metro_port`, `control.metro()`
and `control.metro_reload(&ticket, revision)`. Use
`appsim::metro::negotiated(&control.hello)` to get the approved endpoint
with its port and runtime application ID.

## Use Fast Refresh

Keep React Native's Fast Refresh enabled and edit a component in the
project served by Metro. React Native receives the update on its own
`/hot` WebSocket over the authorized port. No appsim reload command is
needed. Metro can send the edit to every client of the affected module.
Use separate projects or servers when edits must stay isolated.

A compatible component edit can preserve React state. Wait for the new
UI and check the state you expect to keep. The full-load `revision` stays
unchanged on an in-place refresh. Changing hook order, editing a module
that exports other values or losing the development connection can
remount components or require a full reload. An unchanged revision alone
does not prove that an edit reached the screen.

## Read JavaScript console events

Metro's inspector is a separate developer interface with privileged access
to the app. Keep it on a trusted loopback endpoint. Its access controls
are independent of appsim grants. The engine stores no inspector events.

Compatible versions of React Native get a fresh logical device ID per
generation. `inspector_device_id` appears after an inspector request and
a confirmed development load. A request can fail, so fetch a fresh,
bounded `/json/list` response from the approved port. Match exactly one
page by `appId == hello.metro_app_id` and
`reactNative.logicalDeviceId == status.inspector_device_id`. The input
bundle's identifier can differ from the runtime ID. Use
`status.inspector_endpoint(&endpoint, &pages)` to verify the page ID
and local WebSocket address. Send the approved Metro server's HTTP origin
in the WebSocket handshake. Skip attachment if the ID is missing,
ambiguous or stale.

The Node 24 example in `examples/metro-logs.mjs` exposes
`observeConsole({hello, status}, onEvent, onDisconnect)`. It sends only
`Runtime.enable`, forwards bounded primitive values from live
`Runtime.consoleAPICalled` events and returns a close function. Treat
console content as sensitive. Close the connection before reloading or
changing generations and resolve the page again. Avoid attaching alongside
a debugger on versions that allow a single inspector connection.

## Reproduce the checks from source

Use an Apple silicon Mac with the macOS and iOS Simulator SDKs selected
in Xcode, Rust 1.89 or later, Python 3, Node 24 and npm. The engine and
the fixtures are built locally. The test needs no viewer or booted device.
Dependency installation may require network access. The test itself uses
a temporary loopback-only Metro server. The Fast Refresh suite copies the
fixture and its npm dependencies into a disposable directory under
`build/react-counter`. Metro watches only that directory, with Watchman
disabled. Allow space for one extra copy of `node_modules`.

The source export excludes third-party binaries and JavaScript packages.
Supply a local CocoaPods cache with **Debug** simulator slices for
`React-Core-prebuilt` 0.88.1, `ReactNativeDependencies` 0.88.1 and
`hermes-engine` 260318099.0.5. An iOS Debug pod installation for a
matching React Native project can populate this cache. The counter build
reads the podspecs from `Specs/External` and the matching frameworks
and React headers from `External` under the cache root. The default root
is `$HOME/Library/Caches/CocoaPods/Pods`. Set `APPSIM_PODS_CACHE` to
use another root. Keep the inspector and developer settings enabled.

From the repository root, stage the dependencies and build the two
React Native apps. The counter manifest pins React 19.3.0, React Native
0.88.1, Metro 0.87.1 and the Babel packages. The Debug fixture reuses
the exact simulator frameworks from the embedded counter.

```sh
cargo build --locked --release --bin appsim
bash fixtures/Counter/build.sh normal
mkdir -p build/react-counter
cp fixtures/ReactCounter/package.json build/react-counter/
npm install --prefix build/react-counter --ignore-scripts --no-save \
  @react-native/dev-middleware@0.88.1 react-refresh@0.14.2
bash fixtures/ReactCounter/build.sh
bash fixtures/Metro/build.sh
```

Run the endpoint and native checks, then the integrated test. The
`--check` command compiles the Debug bundle and stops its server.
The Python suite starts a new server on a fresh port and closes it on exit.

```sh
node --test tests/metro-endpoint.mjs
node fixtures/Metro/server.cjs --check
xcrun --sdk macosx clang -fobjc-arc -framework Foundation -Wl,-export_dynamic \
  native/metro.m tests/metro-native.m -o build/metro-native-test
build/metro-native-test
APPSIM_CLI="$PWD/target/release/appsim" python3 -B tests/metro.py -v
```

The Fast Refresh test presses the button once, changes a visible string
in the disposable `CounterPanel.js` and waits for the new text. After
the UI settles, it checks the retained count, original module timestamp,
revision and inspector identity. A second press must advance the count
to two. The checkout and shared npm tree are untouched.

A separate test uses two instances of the same Debug bundle. It checks
a distinct JavaScript log marker per instance, reloads one app and
checks that its module timestamp and component state changed while the
sibling stayed intact. Other cases cover an embedded production
JavaScript bundle, a native app without React Native and denied reads.
The embedded case uses the same staged frameworks and exercises a file
source without requiring a separately distributed Release framework.
