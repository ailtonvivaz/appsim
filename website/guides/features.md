# Features and limits

appsim runs one app per instance on your Mac. The Rust engine manages its lifetime and data. A native component handles input and observations. Use the [testing tools](tools.html) to choose what to simulate or inspect for each run.

## Start with a copy

Use a trusted, prebuilt arm64 iOS Simulator bundle. appsim checks the build, prepares a private copy, adapts supported binaries for Mac Catalyst and signs them locally. The original stays unchanged. Use `appsim run` for a temporary session or the [management protocol](protocol.html#management-commands) for a longer workflow.

Network access is enabled by default. Use `--offline` for an app with local data. For a test server, allow a single loopback port and configure your own build to use it. The host and app must be trusted even in offline mode.

## Inspect and interact

| Goal | What you can use |
| --- | --- |
| Find an element | Accessibility tree, element frames, revisions, point inspection and partial coverage flags |
| Check a reading order | [Silent screen reader](reader.html) with local focus, masked secure fields, activation checks and an optional announcement journal |
| Enter a value | Touch, continuous gestures, text editing, clipboard and adjustable controls where supported |
| Change the display | Portrait or landscape when the app allows it, appearance and supported accessibility settings |
| Inspect an outcome | App-only PNG at 1×, 2× or 3×, tree updates and an independent H.264 stream |
| Separate consumers | Observer and driver grants, a renewable owner lease and a separate disposal grant |

Check the commands reported by [hello](protocol.html#live-control) for each running app. A successful delivery only confirms dispatch. Observe a fresh tree and image before deciding if the action worked.

## Simulate app inputs

Start with [permissions and location](protocol.html#permissions-and-location), [background notifications](protocol.html#background-notifications) or [display accessibility](protocol.html#display-accessibility). These settings affect the app process. They leave the Mac’s settings alone.

For the scenarios below, [enable the tools you need](tools.html#open-a-session) when launching offline. Repeat the opt-in on relaunch. The inputs are synthetic. Check hardware behavior on a physical device.

| Scenario | What to verify in the app |
| --- | --- |
| [Biometric prompts](biometrics.html) | Fail a match, cancel a prompt or simulate lockout. Check whether another sign-in path appears. |
| [Foreground notifications](user-notifications.html) | Deliver a test message and send the default action separately. Check which screen opens. |
| [Dates and time zones](regional-clock.html) | Cross a daylight saving boundary and check a displayed time. |
| [Sample libraries](sample-libraries.html) | Compare the contacts, calendar events and photos available under different grants. |
| [Motion and shake](motion.html) | Supply acceleration and rotation samples or send a UIKit shake gesture. |
| [Bluetooth LE](bluetooth.html) | Connect to one virtual battery peripheral, lower its charge and drop the link. |
| [Camera](protocol.html#synthetic-capture) and [microphone](protocol.html#synthetic-microphone) | Exercise supported capture flows with repeatable inputs. |

## Inspect a run

Start with the screen and add a specific observation when you need to explain a result.

- **The screen stopped responding.** Compare [process samples and events](diagnostics.html) with the [exit report](tools.html#interpret-an-exit) if the app stopped.
- **A setting disappeared.** With owner access, [inspect local files, preferences and SQLite tables](app-data.html) in the instance.
- **A request failed.** Inspect [supported loopback HTTP tasks](network-flows.html) or route an explicitly marked test session through a local proxy.
- **A JavaScript edit did not appear.** Check the development bundle, reload and inspect console events with [React Native and Metro](metro.html).
- **A clip needs sound.** [Record supported app audio](audio-output.html) alongside H.264 video. The recording example uses output from the app’s audio engine.

Use disposable data. Treat captured events, file previews, screenshots and recordings as sensitive.

## Compatibility

| Input or behavior | Preview coverage |
| --- | --- |
| UIKit in Swift or Objective-C | Native samples cover input, navigation, observation and lifecycle. Test your own dependencies. |
| SwiftUI | Small scenes exercise state, controls and layout. Native rendering can vary with the host. |
| WebKit | A [local checkout](build.html#local-pix-checkout) exercises an embedded web flow and native return. |
| React Native | Experimental. Nested frameworks, signing and runtime versions affect compatibility. Try the [optional fixtures](build.html#optional-react-native-fixtures). [Metro](metro.html) requires a compatible development build. |
| Measured phones | [Two phone profiles](appearance.html#measured-phone-profiles) offer 402 × 874 points by default or 393 × 852 points, both at 3×. |
| Synthetic layouts | [Three additional profiles](extended-profiles.html) exercise a compact phone, a large phone and a full-screen tablet. Rotate the app to test changes to size classes and safe areas. |
| System UI and hardware | Full operating system emulation, device binaries, App Store downloads and physical device control are outside the preview. |

The runtime uses Mac Catalyst. Typography, glass, separators, system prompts and keyboard behavior can differ from iOS. For appearance-sensitive checks, use the [measurement guide](appearance.html) with a matching iOS Simulator or device reference.

## Choose your interface

[Trail Desktop](https://gettrail.dev) brings mobile targets and automation into one workspace. Its desktop interface for appsim is in development. The engine works independently. Open the [local viewer](viewer.html) for a quick check or [connect your own client](integration.html) over standard input and output.
