# Tools for app instances

Use a trusted arm64 iOS Simulator build and choose the smallest set of tools that covers your test. A desktop client, a test runner and a Rust program can all use the [same executable](../integration.md). No desktop service is required.

## Choose a capability

| Test | Fields on launch or relaunch | Supported surface |
| --- | --- | --- |
| [Network inspection](network-flows.md) | `capture_network` | HTTP and HTTPS data tasks, driver-only URL, headers, timings and bounded bodies. |
| [Local proxy](network-flows.md) | `loopback_proxy` and `loopback_port` | Explicitly marked test sessions using an HTTP proxy on the selected loopback port. |
| [Biometrics](biometrics.md) | `synthetic_biometrics` | Enrollment, pending prompt, match, non-match, cancellation and lockout through supported LocalAuthentication calls. |
| [Inspect app data](app-data.md) | `inspect_data` | Owner-only read access to bounded file and preference previews and SQLite tables in the instance home. |
| [Diagnostics](diagnostics.md) | `diagnostics` | CPU, memory, main queue responsiveness, display-link callbacks, filtered events and a retained [exit report](#interpret-an-exit). |
| [Time and time zone](regional-clock.md) | `simulated_clock` | Direct Foundation wall-clock reads, fixed or advancing time, time zone changes and a [viewer clock](#show-the-instance-time). |
| [React Native development](metro.md) | `metro_port` and the same `loopback_port` | Local development bundle discovery, reload and inspector target matching in compatible debug builds. |
| [Output audio](audio-output.md) | `capture_audio` | Supported AVAudioEngine mixer output, sample pages and an example that records one stream with the video. |
| [Motion](motion.md) | `synthetic_motion` | Driver-supplied acceleration and rotation samples and a separate UIKit shake gesture. |
| [Bluetooth LE](bluetooth.md) | `synthetic_bluetooth` | One virtual peripheral with a read-only battery service. |
| [Sample libraries](sample-libraries.md) | `sample_libraries` | Small, fixed contact, photo and calendar sets filtered by simulated grants. |
| [Foreground notifications](user-notifications.md) | `synthetic_notifications` | In-process delivery, delegate decisions and a separate default action. |

The [silent reader](reader.md) navigates the tree in the client. For announcement history, enable `capture_announcements`. The [display profiles](extended-profiles.md) select the app's logical geometry, scale and device family. These two features also work independently of the tools above.

## Open a session

With `supports_connected_simulation`, only a loopback port requires `offline: true`. Local simulations, diagnostics, inspection and capture can run connected. The port fields are integers from 1 to 65535. The other fields in the table are booleans. A single loopback exception can reach any service listening on that port. Use an isolated test server. A Metro connection and a fixture proxy cannot share this exception.

For example, add these fields to the normal `launch` arguments in the [protocol](protocol.md). Keep the source path, inspected build digest and a unique name.

```json
{
  "offline": true,
  "language": "pt-BR",
  "simulated_clock": true,
  "diagnostics": true,
  "synthetic_biometrics": true
}
```

In Rust, set `LaunchOptions.tools` before launching.

```rust
use appsim::{LaunchOptions, ToolOptions};

let options = LaunchOptions {
    offline: Some(true),
    tools: ToolOptions {
        simulated_clock: true,
        diagnostics: true,
        synthetic_biometrics: true,
        ..ToolOptions::default()
    },
    ..LaunchOptions::default()
};
```

The CLI uses the same names with dashes. For example, to display the app's current clock in the local viewer, build the [sample and viewer](README.md) and run

```sh
target/release/appsim run build/fixtures/swift-uikit/Counter.app \
  --offline --simulated-clock --language pt-BR \
  --viewer "$PWD/build/viewer/appsim-viewer"
```

## Drive a test

1. Keep the owner lease alive during startup, between actions and while launching another app. Renew every ten seconds. A second instance has a separate lease.
2. Wait for interactive health. Check the selected flags, `commands` and `fidelity` in the live `hello` before showing controls. Status records the launch selection. Live commands become available only after the in-process adapters acknowledge the selection.
3. Check `can_drive` separately. Observers can see capability metadata. The new live tool reads and actions require a driver or owner. The management commands `data_sources`, `data_content`, `data_table` and `diagnostic_report` require the owner. Reads take no ticket.
4. Reserve a fresh ticket for each action. On a lost response, query its operation before deciding what to do. A receipt acknowledges dispatch. Verify the outcome with a new read or an app assertion.
5. Stop and confirm cleanup. Use a retained instance for a read-only inspection or a clone for a repeatable experiment. Dispose of unneeded data. To start with an empty home, launch a new instance. A clone copies only the selected storage categories.

Every tool in the table requires a fresh selection on relaunch. Cloning a home never grants those tools. Cursors, development targets, pending prompts, notification IDs and media streams belong to a single generation. Reset them when the target changes. Device settings and existing camera and microphone choices have their own [inheritance rules](protocol.md).

## Show the instance time

When `simulated_clock` is enabled, a dedicated `geometry` read includes `geometry.visual.statusBarTime` for a visible status area. Use this optional ASCII clock text exactly as supplied. The explicit `en-US` profile uses a 12-hour clock. `pt-BR` and the default use a 24-hour clock. Time zone changes apply at the selected instant, including daylight saving transitions.

Respect `statusBarVisible`, `statusBarStyle`, the safe area and any content the app already draws. Refresh the decoration on a quiet screen as well as during video playback. Changing only the displayed minute leaves the coordinate revision and tree identity intact. Raw PNG and H.264 captures contain just the app. The optional status indicators are client artwork. They convey no host signal strength or battery telemetry.

## Interpret an exit

Call `diagnostic_report` with empty arguments and the current target. It returns the instance and generation, stage, cleanup, milestone timestamps, a bounded reason, an exit code or signal when available, the supervisor's force flag and an assessment. Milestones use the engine's continuous millisecond clock. A missing observation stays null. An archived `previous` status can also be projected with `DiagnosticReport::from_status` in Rust.

| Assessment | Interpretation |
| --- | --- |
| `pending` | Exit has not been confirmed. Check the stage and cleanup separately. |
| `requested` or `expired` | The owner requested a stop or its lease expired. Check `forced` for escalation during shutdown. |
| `launch_failure` | The process never reached its first interactive observation. During preparation, `signing_timeout` means a signing or verification step ran out of time. `signing_failed` indicates a failure of that step. |
| `normal` or `nonzero` | The app exited with the recorded code. |
| `signaled` | A signal ended the process. SIGKILL alone cannot establish a crash. |
| `possible_crash` | An unexpected app exit carried a fault-like signal. This is a clue, without a stack trace or a confirmed cause. |
| `interrupted` or `unknown` | Supervision was lost or the evidence is insufficient. |

The report is a projection of lifecycle facts. Live logs, frame timings, audio and network contents are never copied into it. Keep private data out of test apps, logs, captures and exported samples.
