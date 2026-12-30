# appsim client protocol

**Experimental · management 1 · control 2**

The CLI is the public transport. A client needs the executable, a trusted prebuilt arm64 iOS Simulator app and a private place to retain its own credentials and ticket IDs. No registry access, discovery of sockets, source checkout or language binding is required. See the [independent Python client](../../examples/counter.py), [standalone Swift client](../../examples/counter.swift) and [Rust consumer](../../examples/counter.rs).

## Connecting

1. Select one trusted copy of `appsim`. Run `appsim --version` for a human-readable version. Keep this installation available until its instances finish.
2. Run `appsim credentials` once and read `{"auth":"…"}` from stdout. Alternatively generate 32 random bytes with a cryptographically secure generator and encode as 64 lowercase hex digits. Keep that owner secret across reconnects. Never put it in argv, logs or a URL.
3. Run `appsim request` for **one** management request. Write a UTF-8 JSON object followed by LF to stdin. Read one response from stdout and wait for the CLI to exit. Management is available without a live app.
4. Run `appsim control` for a live session. Send `hello` first. Each following request uses the same instance, generation and credential. Exchange one request and its entire response at a time. Use a separate process for video. Closing a bridge leaves the owner's lease unchanged.

All bridges for the same installation must select the same private state root. The default is `~/Library/Application Support/appsim-rust`. An operator may set `APPSIM_RUST_ROOT` to a private absolute directory on a local volume. The engine creates its last component if needed. The public client never needs to open this directory. The authenticated OS account and the selected executable are trusted. A child app shares its process with the native agent. Use trusted inputs only. The profile allows network access.

## Framing and authority

| Request field | Contract |
| --- | --- |
| `v` | Integer 1 for management or 2 for control. Incompatible majors fail before dispatch. |
| `id` | Client correlation string of 1 to 128 UTF-8 bytes. Unique within the client's outstanding calls. This also identifies all chunks of one capture. |
| `auth` | Owner credential or scoped grant, 64 lowercase hex digits. |
| `cmd` | Command name, 1 to 32 bytes. |
| `instance` and `generation` | Include both on every targeted request. Each is 32 lowercase hex digits. An instance owns data. A generation identifies one attempt. |
| `ticket` | 32 lowercase hex digits returned by `reserve`. Supply it on every ticketed change and on `operation` or `cancel`. Omit unused fields or send an empty string. |
| `args` | Object, default `{}`. Keys depend on the command. Unknown arguments and top-level fields are rejected. |
| `timeout_ms` | Integer from 1 to 5000. Default 5000. Bounds a live operation at the supervisor, including queueing and main-thread execution. Allow extra time for CLI startup and delivery. Offline file inspection, copy, signing and cleanup have separate budgets. |

A request is at most 65,536 bytes including LF. Finish a partially sent line within five seconds. The bridge budgets two seconds to write one response, including all chunks of an image. If delivery fails, the bridge closes without appending a second error to a partial frame. A response echoes `v`, `id` and any supplied target and ticket. The final response has exactly one of `ok` or `error`. A malformed or truncated outer frame can terminate the bridge with `id` set to `null`. Discard the bridge on invalid framing, changed binding or lost synchronization. Accept new optional response fields. Require all fields used for a decision. Treat unknown operation states as uncertain. Never downgrade to a different major implicitly.

| Authority | Rights |
| --- | --- |
| Owner | Inspect, reserve and recover its tickets, launch, list its instances, renew, stop, issue grants, inspect history, clone, reopen, reconcile and use live control. |
| `observer` | Status and live observations including screenshots and video. Clipboard, console, announcements and [optional live tools](#generation-local-tools) require a driver or owner. |
| `driver` | Observer rights plus input on the granted generation. Reserve its own mutation tickets. |
| `dispose` | Dispose a closed instance with a ticket reserved under this grant. The owner must request this separate grant explicitly. |

Treat grants as sensitive. They are scoped to a generation. An observer can see application content. Do not issue this grant to an untrusted viewer. A new generation invalidates earlier live grants. For an abandoned run keep the original owner credential for reconciliation.

## Management commands

The target column indicates whether to include the instance and generation. A dash means omit them. Reserve a different ticket for each new intent.

| Command | Target | Ticket | Arguments and result |
| --- | --- | --- | --- |
| `inspect` | — | — | `path` is the app directory as seen by the CLI. Optional `profile` selects the device family for orientation checks. Returns `build`, `bundle`, `executable`, `platform`, `architecture`, `minimum_os`, `orientations`, `supports_initial_url`, `images`, `runtime`, `signer`, `compatibility` and excluded components. Does no launch. |
| `reserve` | — | — | Returns `ticket` and `ttl_ms`. The credential must match subsequent use. Save the ticket *before* submitting the request. |
| `launch` | — | Yes | Send `path`, exact `build`, unique `name`, optional boolean `history`, optional `initial_url` and the environment options below. Names contain 1 to 64 ASCII letters, digits, hyphens or underscores. Returns `instance` and `generation` on admission. |
| `list` | — | — | Array of the owner's current, undisposed instances. |
| `operation` | — | Original | Returns `state`, nullable `instance` and `generation`, and `result` when known. |
| `cancel` | — | Original | Cancels a reserved or queued ticket. Returns the last known operation status. Only `canceled` proves dispatch was prevented by cancellation. |
| `status` | Yes | — | Latest lifecycle record, including last confirmed progress, health, owner deadline, exit and cleanup. |
| `previous` | Yes | — | Last saved status for the specified retired generation after a relaunch, available to the original owner during retention. |
| `grant` | Yes | — | Send `role` equal to `observer`, `driver` or `dispose`. Returns `auth`. |
| `renew` | Yes | Yes | Extends a still-valid lease and returns `expires_ms` after the supervising parent accepts it. |
| `stop` | Yes | — | Idempotent request for termination. Returns `accepted: true` for a live request or the status of an already closed generation. Confirm actual exit separately. |
| `reconcile` | Yes | — | Reports the current holder or finishes recovery of a lost run or an authorized interrupted disposal. Repeat until cleanup is confirmed or explicitly blocked. |
| `relaunch` | Yes | Yes | Send `path` and the original `build`, optionally `history`, `initial_url` and environment options. Requires a stopped, retained instance. Preserves its data and returns a fresh generation. |
| `clone` | Yes | Yes | Send a new `name` and mandatory `include_data: true`. Optional booleans `include_keychain` and `include_permissions` default to false. Returns a new, stopped instance. Use `relaunch` to run it. |
| `history` | Yes | — | Returns `enabled`, `events`, `dropped`, `window_ms` and `max_bytes`. |
| `data_sources`, `data_content`, `data_table` | Yes | — | Owner-only [inspection](app-data.md) of a selected home with `inspect_data` enabled. |
| `diagnostic_report` | Yes | — | Owner-only [lifecycle summary](tools.md#interpret-an-exit) with `diagnostics` enabled. Send empty arguments. Available after exit. |
| `clear_history` | Yes | Yes | Clears retained events and resets the drop counter. A run started with history enabled continues recording future events. |
| `dispose` | Yes | Yes | Use the disposal credential. Requires verified exit. Removes only verified instance storage and releases the name. Confirm `storage` is `disposed`. |

An operation starts `reserved` and can become `queued`, `dispatching`, `complete`, `rejected`, `canceled` or `unknown`. A completed receipt includes `result.value`. A rejected request can include `result.error`. Some validation failures occur before admission, leaving an unused reservation. A repeat with the same ticket, credential, command, target and arguments returns operation evidence when admitted. A conflicting reuse fails. The correlation ID and time budget are independent of the ticket. A previously unknown result must never trigger an automatic resend.

A stopped clone gets its own prepared bundle identifier. The engine rebinds preferences and the matching directory immediately under `Library/Application Support`. It leaves the files inside that directory unchanged. A conflicting destination name or a file in place of that directory prevents publication. Treat every data clone as sensitive. Even with `include_keychain: false`, ordinary app files can carry login state. The keychain option covers only the simulated store. Independent local files do not guarantee independent server sessions or logout behavior.

A reservation is valid only during its original boot session and before the returned deadline. The engine checks these conditions after acquiring the writer lock. Once a reservation expires, both `operation` and `cancel` return `expired` without creating a receipt. Work already admitted to the queue remains cancelable until dispatch even if the original reservation has since expired.

A disposal remains cancelable until its ticket and the `disposing` state commit together. If its caller disappears before that point, reconciliation cancels the queued disposal and keeps the data. After commit, recovery can finish removing the verified directory even when the original caller is gone. The `disposed` state, name release and completed receipt share the final transaction. If that write fails, expect `dispatching` until reconciliation succeeds. Query the same ticket with the original disposal credential.

### Environment options

Use the same `profile` on inspection and launch. The default is `iphone-17-pro`. Other choices are `iphone-15-pro` and three [synthetic layouts](extended-profiles.md) named `iphone-compact`, `iphone-large` and `ipad-11`.

A launch can select `offline` (boolean, false by default) and `loopback_port` (integer from 1 to 65535). An explicit `offline: true` is required in the same request as a port. The process sandbox denies direct networking in offline mode. Specifying a port grants outbound TCP to localhost on just that port. Use an isolated mock server with no upstream connection. By default the app must already use that server. An explicit [test proxy](network-flows.md) can handle marked HTTP sessions. The engine leaves the host proxy and trust store alone. These socket rules cover the launched process.

WebKit fetches resources in a separate process. Only an offline launch with a port grants the prepared outer app the network client entitlement. For that launch the agent installs a WebKit content rule list before programmatic navigation. It allows local documents and HTTP or HTTPS requests to `127.0.0.1`, `localhost` or `[::1]` on the chosen port. It blocks other web requests by default, including redirects and subresources. If the rule list cannot be installed, web view creation fails. Removing all lists from a bound controller reinstalls the engine list. HTTP pages remain outside the local DOM projection.

Use trusted test apps and local content. WebKit filters page requests. The policy does not cover the entire host. It does not certify isolation of system services. Without a port the engine keeps the original network denial and WebKit may end its content process even for a static page.

The optional `language` accepts `en-US` and `pt-BR`. It sets process-local language and locale preferences at launch. The app needs its own matching localization. Without an explicit choice, the simulated keyboard and permission controls use English and the app keeps its language defaults.

Cloning preserves the environment. An omitted profile or language on relaunch retains that value. Omitting both network options preserves the prior network policy. Setting `offline` explicitly replaces the entire network policy, so `offline: true` alone removes a previous exception. Check `profile`, `language`, `offline` and the nullable `loopback_port` in status and `hello`.

A generation with `hello.supports_connected_simulation: true` accepts local adapters in either network mode. Host camera and microphone access and host permission dialogs remain blocked by the launch policy. Connected apps can transmit simulated inputs to their configured endpoints. Use trusted test data.

Changing offline mode requires relaunch. The launcher installs the process network sandbox before execution. A reversible switch for the open app would require a separate network enforcement layer, a policy for existing connections and separate coverage of WebKit and background services. A URLSession hook alone cannot enforce this across sockets.

Set `synthetic_camera: true` or use `--synthetic-camera`. The engine requires confirmation from the app process before advertising a configurable camera. Relaunches and clones retain the opt-in, unless explicitly disabled. A new generation starts with source 1 and no QR payload. The simulated camera permission is independent of this option.

For a [synthetic microphone](#synthetic-microphone), request `synthetic_microphone: true` or use `--synthetic-microphone`. Cloning and relaunch retain this option unless explicitly disabled. Permission to record is a separate simulated grant.

To observe a bounded set of output events, set `console_level` to `debug`, `info`, `warning`, `error` or `fault` on launch or relaunch. The CLI accepts `--console-level`. This option applies to one generation only. A clone or a relaunch without a new explicit level has no collection. Check the level and `commands` in `hello` before reading.

To inspect app accessibility announcements, request `capture_announcements: true` for the current launch or relaunch. The CLI flag is `--capture-announcements`. Omission and `false` disable collection. A new generation and a clone both start with collection off unless explicitly enabled at launch. This option is independent of the console level and any accessibility preferences.

### Generation-local tools

The [tool guide](tools.md) lists launch arguments and how to test each surface. Only the restricted loopback endpoint requires `offline: true`. Active flags are echoed on `status` and `hello`. Disabled options and their live commands are omitted. A clone or a relaunch without a fresh selection leaves these tools disabled. Extra booleans must be actual JSON booleans. The two port arguments must be positive 16-bit integers.

All live reads in this table require a driver or the owner. Omit the ticket. All actions in this table require that same authority and a fresh ticket. The action result is a dispatch receipt or an earlier operation record on replay. Read state again to establish the outcome.

| Launch field | Fidelity key and value | Read commands | Actions |
| --- | --- | --- | --- |
| `capture_network` | `network_flows: partial` | [`network_flows` and `network_flow`](network-flows.md) | — |
| `loopback_proxy` | `loopback_proxy: fixture_http` | — | [Marked test sessions](network-flows.md) only |
| `synthetic_biometrics` | `biometrics: simulated` | [`biometrics`](biometrics.md) | `biometric_enrollment`, `biometric_response` |
| `inspect_data` | `app_data: read_only` | [Management reads](app-data.md) only | — |
| `diagnostics` | `diagnostics: process_sample` | [`diagnostics` and `diagnostic_logs`](diagnostics.md) | — |
| `simulated_clock` | `regional_clock: foundation` | [`regional_clock`](regional-clock.md) | `set_regional_clock` |
| `metro_port` | `metro: react_native_dev_server` | [`metro`](metro.md) | `metro_reload` |
| `capture_audio` | `audio_output: partial` | [`audio_output` and `audio_samples`](audio-output.md) | — |
| `synthetic_motion` | `motion: simulated` | [`motion`](motion.md) | `set_motion`, `shake` |
| `synthetic_bluetooth` | `bluetooth: simulated` | [`bluetooth`](bluetooth.md) | `set_bluetooth` |
| `sample_libraries` | `sample_libraries: partial` | [`sample_libraries`](sample-libraries.md) | — |
| `synthetic_notifications` | `user_notifications: simulated` | [`user_notifications`](user-notifications.md) | `deliver_notification`, `respond_notification` |

Capture works without a port. The fixture proxy and Metro require `loopback_port` for their isolated local endpoints. The `metro_port` value must match `loopback_port` and excludes `loopback_proxy`. Only an active Metro selection adds `hello.metro_app_id`, the staged identifier seen by the inspector. Do not infer it from the original bundle. A matching port alone cannot establish an active React Native target.

The [silent reader](reader.md) is a client of the ordinary tree, hit-test, touch and optional announcement commands. It adds no server-side focus state.

### Open the first scene with a URL

Supply `initial_url` on `launch` or `relaunch` for one generation. Use `Client::launch_with_url` or `Client::relaunch_with_url` in the Rust SDK. This field is never inherited by a later launch or a clone. Use `open` with an active app for a separate warm delivery.

Check `supports_initial_url` on `inspect`. A true value means the source bundle has a scene manifest and at least one eligible custom scheme. It does not promise a route handler. Older engines may omit this field. Both cold and warm requests require a declared scheme. Scheme matching ignores ASCII case. Send an encoded URL of up to 2048 UTF-8 bytes. Raw whitespace, controls, malformed percent escapes and credentials in the authority are invalid. Web, file and common system schemes such as `app-settings` are unsupported. The engine never asks the host to open the URL.

The launch request travels over private pipes and a private control socket. The engine keeps the URL out of command lines, the environment, lifecycle records and operation results. The app can display, retain or transmit its input. Use disposable values. The first application scene receives its URL through `UIScene.ConnectionOptions.urlContexts`. A scene that cannot receive the context fails startup. The engine never follows up with a synthetic warm callback. App-delegate launch options and universal links are outside this contract.

A receipt proves admission. Confirm delivery by observing the destination in the app. Reusing the same ticket and arguments returns the prior result. Changing only the URL on an admitted ticket is a conflict.

### Recover a lost launch reply

Use actual returned values in place of the symbolic strings below. Each outbound line goes to a fresh `appsim request` process. Each inbound line represents the corresponding stdout. The first client can disappear after sending the launch.

```json
{"v":1,"id":"a","auth":"<owner>","cmd":"reserve"}
{"v":1,"id":"a","ok":{"ticket":"<launch>","ttl_ms":300000}}
```

```json
{"v":1,"id":"b","auth":"<owner>","cmd":"launch","ticket":"<launch>","args":{"path":"Counter.app","build":"<inspected digest>","name":"run-7"}}
```

A fresh client can query the ticket using the saved owner secret alone.

```json
{"v":1,"id":"c","auth":"<owner>","cmd":"operation","ticket":"<launch>"}
{"v":1,"id":"c","ticket":"<launch>","ok":{"state":"dispatching","instance":"<instance>","generation":"<generation>"}}
```

Use those two handles to query `status`. If there is no live holder and the record remains unresolved, request `reconcile`. If the ticket is still `reserved`, cancel it and check the returned state before treating a new launch as safe. An expired or missing ticket carries no proof of a past effect. Inspect the owner's instance list and retained records before making a new decision.

### Lifecycle and deadlines

A launch normally progresses from `reserved` through `preparing`, `starting` and `running` to `stopping` and `exited`. A clone starts `cloning`. Health can be `unavailable`, `channel_ready`, `no_surface`, `interactive`, `stalled`, `disconnected` or `unknown`. A responsive surface can still be loading its first controls. Check the intended target explicitly.

Renew every 10 seconds, including during preparation. The lease is 30 seconds. Allow 120 seconds from admission to interactive readiness. Deadlines and progress fields ending in `_ms` in status are elapsed milliseconds on the host's continuous clock within this boot. Host sleep counts toward expiry. A supervisor heartbeat is expected every second with a five-second awake silence budget. The parent requests termination, waits up to three seconds before escalation and allows two further seconds for confirmation. Start reconciliation with a ten-second budget once recovery is possible.

While preparing the private copy, the engine signs each item and then verifies it strictly. Each invocation of the signing tool has a ten-second awake budget. The owner can renew or stop during this work. A tool timeout reports `signing_timeout`. An unsuccessful signature or verification reports `signing_failed`. Neither condition publishes the app or triggers a retry. The overall launch deadline still applies.

A successful `status` query can report `stage` equal to `exited`, `reason` equal to `app_exit` and `exit` equal to `{"code":23,"signal":null,"forced":false}`. The command succeeds even though the application failed. Preserve the stop trigger, observed exit and cleanup separately. Missing exit evidence is `null`. A run is closed only at `stage: exited` with `cleanup: complete`. `blocked` requires recovery evidence. `held` means another process still owns the lock. Never signal a PID from a client.

The wait result can also contain `exit.observation` on Darwin. This optional object covers only the parent's direct child. `termination_requested` records whether the parent requested termination. `exec_observed: true` means that the system reported an executable image change after launch supervision began. It does not prove that the new image reached the control handshake. `detail` is present only when the system reports a single recognized exit detail, one of `memory`, `code_signature` or `decryption`. A signal alone cannot identify a cause. Collection never waits for an additional event and has no effect on the exit classification, cleanup or retry policy.

The following status fields are additive. A missing or null observation is not evidence that the corresponding event never happened.

| Field | Meaning |
| --- | --- |
| `engine_version`, `last_stage` | Recorded creator version and last phase before termination or recovery. Older records can lack both. |
| `started_ms`, `spawned_ms`, `channel_ms`, `interactive_ms` | Admission, recorded child identity, successful agent greeting and first usable surface, respectively. |
| `progress_ms`, `last_probe_ms` | Last record update and most recently persisted successful UI probe. Routine probes are coalesced. |
| `stopping_ms`, `confirmed_ms` | Beginning of termination and confirmation of quiescence. The latter can come from later reconciliation. |
| `exit_kind` | `normal`, `nonzero`, `signaled`, `forced` or `unknown` when a wait result exists. A nonzero code alone cannot identify a crash. |
| `fidelity` | Feature limits recorded when the agent connected. Read the same keys in `hello` before driving the app. |
| `reconcile_required` | True if the supervisor identity is gone or cannot be verified for an unresolved run. |
| `recovery` | `recorded_child` or `unpublished_launcher` when recovery verified a surviving process and then confirmed its exit. This does not supply a wait status. Otherwise null or absent. |

If both lifecycle processes die, use `reconcile` from an authorized management client. Recovery of an unreported launcher requires a unique holder of the original generation lock in the original process group and verified image identity. Changed or ambiguous evidence yields `cleanup_blocked`. Keep the instance and credentials for recovery. The engine has no resident system service to initiate recovery after total loss.

A confirmed pre-dispatch `deadline` rejects the job. An incomplete response after submitting a mutation can instead produce `outcome_unknown`. Query its original ticket in either case. The engine checks the deadline again on the UI thread. A health probe has a one-second UI budget. The transport allows five seconds to drain a late probe response and closes a partially read channel before another sequence can use it. An expired UI dispatch can still be draining. A later observation waits for the single in-flight UI slot within its own deadline. The agent queues no extra block during this wait and never repeats the expired action. A new mutation cannot wait behind that outstanding dispatch.

## Live control

A new `appsim control` process accepts a stream of commands. Verify that `hello` matches the engine, major, target, inspected build and required commands before proceeding. A command can exist with limited coverage.

The command list describes the engine. The optional boolean `can_drive` describes the current grant. It is true for owners and drivers, false for observers. Older engines may omit it. A client can disable input for a read-only grant while keeping observations and video active. Every request still requires authorization at dispatch.

`inspect` and `hello` include the selected device family's supported axes in `orientations`, an array of `portrait`, `landscape` or both. The first entry is the launch axis. The supervisor binds the declaration to the verified staged copy. An unsupported rotation returns `unsupported` before admission and leaves a fresh ticket reserved. The caller can cancel it. Read the [orientation rules](visual.md#supported-orientations) for limits. Older engines may omit both the orientation array and the grant hint.

Rust clients can use `Control::supports_orientation` and `Control::can_drive`. A missing hint returns `None`. `Control::rotate` accepts a ticket and an `Orientation`. It rejects a known read-only grant or disallowed axis before submission. A successful dispatch still requires a separate surface observation.

| Command | Arguments | Success |
| --- | --- | --- |
| `hello` | None | Engine, version, protocol, instance, generation, build, original bundle identifier, commands and feature fidelity. |
| `geometry` | None | Current surface, display scale, orientation, revision and sequence. See [phone measurements](visual.md) for the optional `geometry.visual` object. A visible status bar can report `statusBarStyle` as `automatic`, `light` or `dark`. A change in that foreground preference alone leaves point coordinates valid. An explicit `geometry` query on a clock-enabled instance can also return `geometry.visual.statusBarTime` for a visible status area. This is ASCII `H:mm` or `HH:mm` with hours from 0 to 23 and minutes from 00 to 59. It is [display metadata](tools.md#show-the-instance-time) and is absent from embedded tree and capture geometry. |
| `tree` | Optional `since` containing a previous 64-character revision and optional boolean `containers` | Full `nodes`, `geometry`, `partial`, `sequence` and `revision`. A complete matching observation may return `unchanged: true` with revision and sequence. |
| `hit_test` | Logical `x` and `y`, numeric geometry `revision` and optional boolean `containers` | Same projection as a full `tree` with a `hit` object. No ticket, `since` or input effect. See [point inspection](#point-inspection). |
| `settle` | `quiet_ms` from 50 to 2000 | `stable`, elapsed time and either the observed revision or a reason such as `timeout` or `partial`. A complete observation can return `timeout` as soon as the required quiet interval can no longer fit in the remaining time. A partial tree cannot establish stability. A quiet tree does not prove that pixels have settled. |
| `adjust` | Ticket, `revision`, `x`, `y`, `target` and `direction` | Invoke an [accessibility adjustment](#adjusting-a-control) on an observed native control. |
| `touch` | Ticket, `x`, `y` and the numeric geometry `revision` | One press and release, then `dispatched: true` and a sequence. Read a new tree and capture to verify the effect. |
| `pointer` | Ticket, `pointer_id`, `phase`, `x`, `y`, `revision` and `tap_count` on begin | Deliver one phase of a continuous contact on this connection. |
| `double_tap` | Ticket, `x`, `y`, `revision` | Two press and release cycles with one receipt. |
| `swipe` | Ticket, `x`, `y`, `to_x`, `to_y`, `ms`, `revision` | Move one contact between endpoints. |
| `long_press` | Ticket, `x`, `y`, `ms`, `revision` | Hold a single contact. |
| `multi_touch` | Ticket, `points`, `ms`, `revision` | Supply two to five simultaneous paths. Each object has `x`, `y`, `to_x` and `to_y`. Equal endpoints keep a contact stationary. |
| `type` | Ticket, `text` and `revision` | Enter 1–512 UTF-8 bytes into the focused field. U+0008 deletes backward. Missing focus returns `no_focus`. |
| `fill` | Ticket, `text` and `revision` | Replace the entire focused field with up to 512 UTF-8 bytes. An empty string clears the field. See [replacing text](#replacing-text). |
| `key` | Ticket, `key` and `revision` | Send a negotiated [editing key](#editing-keys) to the focused field with `Control::key` and `EditKey`. |
| `rotate` | Ticket and `orientation` equal to `portrait` or `landscape` | Dispatch receipt. Wait for fresh geometry before sending coordinates. |
| `look` | None | Viewport, appearance, content size, orientation, keyboard and environment observations. |
| `appearance` | Ticket and `value` | Select `light`, `dark` or `system`. |
| `accessibility_setting` | Ticket, `name` and `value` | Set an [app-visible status signal](#accessibility-signals) for this generation. |
| `display_setting` | Ticket, `name` and `value` | Select a [display accessibility preference](#display-accessibility) for this generation. |
| `text_size` | Ticket and `value` | Select `XS`, `S`, `M`, `L`, `XL`, `XXL`, `XXXL` or one of `AccessibilityM` through `AccessibilityXXXL`. |
| `permissions` | None | Simulated permission states and pending requests for this instance. |
| `permission` | Ticket, `name` and `value` | Set a simulated permission. Host permissions are independent. |
| `location` | Ticket, either `lat` and `lon` together or boolean `enabled` | Supply coordinates within ±90 and ±180 degrees, or change service availability when `hello.supports_location_services` is true. |
| `camera` | None | Synthetic availability, authorization, session state, position, counters and selected source. |
| `camera_source` | Ticket, `source` 1 or 2 and optional `qr`, or `"png"` with `path`, or `"off"` | Select a local test image. Omitting `qr` clears the overlay. |
| `microphone_source` | Ticket, `source` equal to `"wav"` with `path` and optional boolean `repeat`, or `"tone"`, `"off"`, `"silence"` | Select recorder input. |
| `microphone` | None | Observe synthetic recorder state when enabled, including as an observer. |
| `announcements` | Driver or owner, optional `after` and `limit` | One non-consuming page of app announcements when explicitly enabled |
| `console` | Driver or owner, optional `after` and `limit` | One non-consuming page of redacted events, when enabled. |
| `open` | Ticket and `url` | Deliver a custom scheme declared by this bundle, up to 2048 bytes. No desktop handler or external scheme is invoked. |
| `clipboard` | None, driver or owner only | Read the instance's ephemeral text board. |
| `set_clipboard` | Ticket and `text` | Write up to 8192 UTF-8 bytes. Empty text clears the board. |
| `lifecycle` | None | Simulated state, separate host app and scene states and `processSuspended: false`. |
| `notification_status` | None | Read the latest simulated background fetch result without consuming it. |
| `background_notification` | Ticket and `data` | Driver only. Invoke the app delegate in an already simulated background state. |
| `app_state` | Ticket and `value` | Simulate `background` or `foreground` notifications and delegate transitions. Repeating the current state emits no new transition. |
| `traffic` | None | Partial process-local totals for observed URL session data tasks, including HTTP errors, bytes and elapsed milliseconds. |
| `shot` | Optional integer `scale` of 1, 2 or 3, default 1 | PNG chunks followed by metadata. |
| `app_rate` | Integer `fps` of 0 or 30 through 60 | Driver or owner, no ticket. Returns `{"fps":n}` and saves the instance setting. |
| `stream_rate` | Integer `fps` from 0 to 60 | Driver or owner, no ticket. Returns `{"fps":n}` on a separate control channel. |
| `stream_status` | None | Latest producer state and counters in this generation. Read from a separate control channel. |
| `stream` | Optional integer `fps` from 1 to 60, default 30, and `scale` of 1, 2 or 3, default 1 | H.264 header followed exclusively by binary frames. This ends JSON mode. |

`ticket` belongs at the top level. Other command parameters belong in `args`. The origin is the upper left of the current surface, in logical points. Coordinates increase right and down. A node's `frame` is `[x,y,width,height]`. Use the midpoint for the counter. The display scale in `geometry` describes the surface. PNG and video default to one pixel per point. Request a supported scale explicitly for higher resolution. The stream rounds scaled dimensions down to even pixels. Recheck geometry after rotation. The numeric geometry revision and the string tree revision have different lifetimes. Drop cached observations when a generation changes.

Durations are integers from 50 to 4000 milliseconds and must fit inside the request deadline. Coordinates are logical points even if the capture or video is scaled. All contacts use the same geometry revision. A dispatch receipt acknowledges delivery to the input mechanism. Observe the target's state before proceeding. If part of an action might already have happened, recover its original ticket and avoid replay.

Text input and editing actions require a driver or owner, a live geometry revision and a focused, editable responder. `type` preserves the supplied text, apart from U+0008. The on-screen keyboard applies the field's capitalization traits as its keys are tapped. `select_all` requires the text input protocol. Selection does not copy the contents. In a text view, Return inserts a line break. In a text field, its delegate can veto Return. An accepted Return sends the editing exit event. Verify the app's response separately from the dispatch receipt.

### Editing keys

Check `key` in `commands`. A legacy response without `edit_keys` supports `select_all`, `delete_backward` and `return`. An explicit list includes those three names and any supported extensions. Entries are unique lowercase ASCII names of at most 32 bytes, starting with a letter, with optional digits and single underscores between parts. Ignore unknown well-formed names. The engine advertises `fidelity.key` as `focused_field`. An observer can read the capabilities but cannot edit. Unsupported extensions fail the SDK's preflight before consuming a ticket.

| Extension | Result in a standard editable text field or view |
| --- | --- |
| `move_left`, `move_right` | Move the caret by a character or collapse the active selection to the requested edge. Reaching a document boundary is a no-op. |
| `select_left`, `select_right` | Move the active end of the selection. Reversing direction shrinks it and can carry it across the anchor. An edit, different target or externally changed range invalidates the saved anchor. |
| `copy`, `cut` | Copy selected text to the instance board. Cut proposes a single empty replacement covering exactly the selected range. An empty selection or a delegate veto leaves the board unchanged. A secure editor rejects both operations with `unsupported`. |
| `paste` | Apply one plain-text replacement from the instance board. An empty board leaves even a nonempty selection intact. The destination app controls acceptance and formatting. |

The extensions reject active marked text with `conflict`. A selection or paste source beyond 8,192 UTF-8 bytes returns `oversize` before the edit. Pasting allows LF only in a multiline editor. Other control characters and U+2028/U+2029 are rejected. Clipboard operations do not use the desktop clipboard, paste service or menu. Only the instance's authorized `clipboard` read returns text. Editing receipts omit it. As with other edits, observe actual app state before continuing. See the [selection checks](../../tests/selection.py) for composition, ownership, vetoes, secure fields and duplicate tickets.

### Replacing text

Use `Control::fill(ticket, geometry, text)` to replace a value and `Control::clear(ticket, geometry)` to erase it. Both send one `fill` request. Check the command list in `hello` first. A client can still use `type` when a form expects separate keystrokes.

The target is the editable `UITextField` or `UITextView` that holds focus when the main queue starts the operation. The geometry revision identifies the surface. It cannot establish that focus is unchanged since an earlier observation. A missing editor returns `no_focus`, an unsupported input type returns `unsupported` and an active composition returns `conflict`. A line feed is allowed only in a text view. Other C0 controls, DEL, C1 controls, U+2028 and U+2029 return `invalid_request`.

The adapter selects the document and checks focus and selection before sending one insertion or backward deletion through UIKit. For a standard field or text view the adapter consults the app’s delegate before the edit. A delegate may supply its own formatting and decline the default change. On approval, focus, window, document length and selection must still agree with the proposal. The same checks apply to literal typing, backspace and the touch keyboard. Backspace at a caret proposes the preceding character, including all units of a composed emoji. Clearing an empty document sends no deletion. Selection can run application code, so a lost target or uncertain delivery after selection returns `outcome_unknown`. Query the original ticket and inspect the app before deciding on any new edit. The engine never follows focus to a second editor. It does not copy the old text or use a clipboard. A `dispatched` receipt can reflect a vetoed or reformatted edit. Verify the resulting value or an independent app signal, such as the length of a secure entry.

### Single-app Home screen

When `hello.fidelity.home` is `engine_screen`, a successful `app_state` with `{"value":"background"}` presents an engine-rendered Home screen. The process remains alive. The app receives its usual simulated transitions. No UIKit window, key window change or app accessibility element is installed. Pending permission prompts must be resolved before switching. Background fetch and permission controls remain available under their usual rules.

On Home, `geometry.screen` is `home`, the status bar is hidden and the numeric revision changes on entry and exit. Read fresh geometry for input. `shot` and `stream` show the bundle icon (or a neutral tile) and localized app name. Both tree projections expose only the button `appsim.home.app`. Its frame is in points. `hit_test` reports `exact` at index 0 inside that frame and `none` on the background. Rotation and appearance changes update the screen. Once delivered, a static Home frame needs no further sampling. A new video subscription receives its own first frame. The existing app and stream rate controls remain independent.

Send a ticketed `touch` at the button center or begin and end a `pointer` contact inside the icon without leaving it. This performs the same foreground transition as `app_state` with `{"value":"foreground"}`. A background tap or canceled pointer leaves Home visible. Successful Home input receipts include `app_state` equal to `background` or `foreground` immediately after dispatch (Rust `Dispatch::app_state`). A replay returns the stored result and never activates the app again. Use `lifecycle.state` for the current state. Editing returns `no_focus`, adjustments return `stale_target` and other unsupported gestures cannot reach the hidden app.

### Background notifications

Require both commands and `hello.fidelity.background_notification` equal to `simulated_fetch`. An observer may read the result. Only a driver or owner can submit a notification. The simulation invokes the running app's `application:didReceiveRemoteNotification:fetchCompletionHandler:` method on the main thread. It makes no APNs registration or network request of its own. It does not start a terminated app, change alert permissions, display a banner or render a live activity. App code may process and store the supplied data. Use synthetic input.

1. Read `notification_status`. If `available` is false, the current app delegate has no supported fetch handler.
2. Use `app_state` to move to `background` and confirm the change through `lifecycle`. Resolve any permission prompt first.
3. Reserve a fresh ticket and call `background_notification` with an argument such as `{"data":{"example":"double"}}`. The `data` object holds up to 64 string pairs. Keys are nonempty, contain no control characters, use at most 128 UTF-8 bytes and exclude `aps`. Values exclude NUL. The compact JSON payload, including the adapter's `"aps":{"content-available":1}`, is limited to 4,096 bytes. Each pair appears at the top level beside `aps`.
4. A successful receipt confirms dispatch. Reusing the same request and ticket retrieves its receipt. Read `notification_status` separately for the completion and verify the expected effect in the app. A pending fetch, foreground state or unresolved prompt produces `conflict` on a new delivery.
5. Restore `foreground` explicitly when appropriate. This transition leaves the result intact.

The status contains only `available`, `deliveries` and `result`. The initial result is `idle` with zero deliveries. Each invocation increments the counter, replacing the prior result with `pending`. The first completion within 30 seconds yields `new_data`, `no_data`, `failed` or `invalid_result`. An exception before completion records `exception`. Without a completion the result becomes `expired` and the next submission may proceed. A late or duplicate callback cannot change a newer result. A new process starts with no deliveries. The Rust client offers `Control::background_notification(ticket, &data)` with a string map and `Control::notification_status()`.

### Permissions and location

Simulated permission names include `camera`, `microphone`, `photos`, `photos-add`, `contacts`, `calendar`, `reminders`, `location`, `motion`, `notifications`, `tracking` and `speech`. Use `undetermined`, `granted` or `denied`. Photos, contacts and calendar additionally allow `limited`, location allows `always`, `once` and `granted_approximate`, and notifications allow `provisional`.

A named change can also answer a pending prompt. The wildcard `*` with `granted` or `denied` answers pending prompts and sets `next` for subsequent requests. This leaves previously decided services unchanged. With `undetermined` the wildcard clears all decisions, reduced location accuracy and the automatic policy. Inspect `states`, `waiting` and `next` separately.

The application and the driver use the same permission store. A launch loads saved decisions from private instance storage. Temporary location access (`once`) and the automatic policy expire at process exit. A temporary choice replaces any saved grant. A confirmed failure to verify or replace saved state returns `storage_failed` with a rejected ticket. A lost connection during the change can still leave the result unknown. An unreadable or malformed manifest prevents startup. A clone includes decisions only by explicit request. A legacy record that combines always authorization with reduced accuracy loads as `granted_approximate`. This preserves reduced accuracy and narrows the grant to foreground use.

The global location service is simulated independently inside each app process. The Rust SDK exposes `location_services(ticket, enabled)` and `Permissions.location_services_enabled`. Check `permissions.locationServicesEnabled` separately from the saved `states.location`. Older peers can omit this field. Each launch starts with services enabled. Disabling clears the cached fix, presents effective denial to the app and completes outstanding requests with a denial. It preserves the stored decision and does not consult the host. While disabled, requests for permission do not start a prompt and supplying coordinates returns `unsupported`. Resolve a pending location sheet before attempting to disable services. After re-enabling, a continuous subscription needs a fresh fix and a completed one-shot request must be made again.

An authorized simulated location manager that calls `requestLocation` before a fix waits for the first supplied coordinate. A one-shot request completes once. Cancel it with `stopUpdatingLocation`, switch to continuous updates with `startUpdatingLocation`, or revoke authorization to complete it with a denial. A later request can use the latest supplied fix. These operations never start the host GPS. A foreground transition lets an app reread a simulated permission changed while it was in the background.

Authorization and accuracy changes notify each registered manager once per observed transition. Repeating the same setting does not issue another callback. Revocation ends a pending single request and pauses a continuous subscription. While paused, coordinate updates produce neither data nor additional denial callbacks. Authorization alone never replays a point into a paused subscription. A new fix resumes a watch unless it was stopped. A new explicit request can use the latest simulated point. The simulated service reports itself as enabled independently of app authorization.

### Accessibility observations

The default tree lists exposed accessibility elements. When `hello.supports_tree_containers` is true, `containers: true` also includes identified layout groups. A `container` has an `id` and `frame`, without a label or value. It can identify a screen even when every actionable control is a child. Target a control for input. Identifiers can repeat and some frameworks expose no group for a given view. Keep separate revisions for the two projections. The Rust calls are `tree_with_containers()` and `tree_with_containers_since(&previous)`.

A native node keeps its full logical `frame` when a scrolling list or another clipping ancestor crops it. The observer intersects the window with rectangular clipping bounds along the owning view's real parent chain, even if accessibility groups skipped those views. A fully clipped item remains in the tree with `offscreen: true`. A partially exposed leaf whose center is outside the visible region carries `covered: true`. An exposed strip may still match a point inspection and receive a direct touch. The center remains ineligible for target waits and accessibility adjustments. Arbitrary masks and nonrectangular edges are outside this approximation. See the [clipped control checks](../../tests/clipped_targets.py).

A full observation includes `scrolling: true` while a visible native scroll view is tracking, dragging, decelerating, zooming, bouncing after zoom, or animating a scroll or zoom. A leaf also carries `scrolling: true` when the center hit belongs to that view or a descendant. Both flags participate in the tree revision. Idle views and older engines omit them. Use `Tree.scrolling` to read the aggregate in Rust.

A full `tree` or `hit_test` observation also includes `transitioning: true` during a detected UIKit presentation, dismissal or animated navigation transition. An interactive transition stays active during the gesture and while UIKit completes or reverses it. The flag is part of the tree revision and is omitted at rest. Rust exposes `Tree.transitioning` and defaults to false for older engines. This flag tracks controller transitions, so arbitrary layer animations and app timers can still run while it is absent.

`settle` starts the quiet interval on a complete stationary observation. An active transition or a moving scroll view resets it even after the rounded bounds have stopped changing. The check covers the visible native hierarchy, including clipped ancestors. It cannot predict app-specific gestures, timers or future rendering.

The Rust SDK's `wait_for_target(identifier, timeout)` performs reads only. It looks for a single non-container element with that ID, includes groups in the uniqueness check when supported and requires a complete observation. A disabled, covered, offscreen or empty frame cannot qualify. An active scroller on the center hit path also prevents readiness. A stationary sibling can still qualify while the list moves. A controller transition resets the observation interval for every target on the surface, including stationary siblings. The center must be inside the surface. Observations of the same role, frame and geometry must span at least 100 ms. Changes to other nodes do not reset the wait. A duplicate ID, missing target or persistent partial tree eventually yields `deadline`. A read in flight may use the transport's additional second to drain, but a late observation cannot satisfy the wait.

`ReadyTarget` contains `geometry` and logical coordinates `x` and `y` from one observation. The application can change after the read. Reserve a ticket for one intentional tap and verify its effect separately. The wait never taps, scrolls, reserves a ticket or retries a mutation.

The native reader limits traversal to 90 levels below a window, 4096 children per object, 16384 distinct objects, 32768 child references and 4096 reported nodes per read. It omits fields over 8192 UTF-16 units and uses a conservative two MiB estimate for native nodes. Exhausting a limit or running out of observation time can yield a partial tree. A partial tree never returns `unchanged` or proves that an element is absent. An app callback that blocks the UI can still cause a timeout.

Web observations cover the main document of eligible local web views. They omit form values, link destinations and child frames. A web snapshot always marks the tree partial. Document readiness can precede rendering. Confirm a visible effect independently before the next gesture. A same-document fragment of `about:blank` is eligible. The fragment itself is never returned. The local reader treats form controls and composite entry fields as opaque subtrees, including their read-only descendants and output text. Attribute-based projections cannot guarantee that unrelated page text is free of sensitive data. After a scroll or navigation, request a fresh partial snapshot and use the new coordinates.

The traffic report has `partial: true` and an `available` flag. `started` equals `completed` plus `in_flight`. `failed` counts transport failures including cancellations, while `http_errors` counts final HTTP statuses of 400 or greater among `http_responses`. `bytes_received`, `bytes_sent` and `duration_ms` sum completed tasks. No per-request data is retained. Other transports, unobserved task subclasses and system processes can be absent.

An example rejected tap and the response follow. Recovery requires a fresh observation and a deliberate new intent.

```json
{"v":2,"id":"d","cmd":"touch","auth":"<owner>","instance":"<instance>","generation":"<generation>","ticket":"<tap>","args":{"x":154,"y":184,"revision":1}}
{"v":2,"id":"d","instance":"<instance>","generation":"<generation>","ticket":"<tap>","error":"stale_geometry"}
```

### Point inspection

A client may inspect a point with an observer grant. Check for `hit_test` in the advertised command list. Convert the point into the logical coordinate space of the displayed frame and use that frame's **geometry** revision. A point on the right or bottom edge is already outside the surface. A missing or invalid coordinate is an invalid request. Refresh the frame after `stale_geometry`. A fresh read can still see a different screen with the same dimensions.

The reply includes a fresh, filtered tree. `hit.kind` describes the closest public leaf on the receiving view's path. Only `exact` and `grouped` include `hit.index`, a zero-based index into this response's `nodes`. A group can represent private descendants or a virtual element. Never cache the index across reads or transfer it to a tree with a different `containers` option. The point and result are excluded from the tree hash. Coverage refers to the center of a frame, so a partly covered control may be reachable at a different point.

| Kind | Observation |
| --- | --- |
| `exact` | The receiving view is the public leaf at the point. |
| `grouped` | An accessible ancestor or a single virtual element represents the recipient. |
| `ambiguous` | Multiple public leaves are equally close. No winner was selected. |
| `none` | No qualifying visible leaf represents the recipient. A label or a container at the point is insufficient. |
| `partial` | The observation was incomplete, including any visible web content. |

A point inspection sends no touch. It cannot predict gesture recognizer decisions or guarantee that a subsequent action reaches the same target. Secure fields and embedded content retain the same redaction rules as `tree`. On the test host, networking restrictions can prevent even an embedded HTML document from becoming ready. A web view in that state still forces a partial answer.

### Adjusting a control

Check for `tree` and `adjust` in `hello.commands`, `hello.fidelity.adjust` equal to `simulated` and `can_drive` equal to `true`. A complete stationary tree can expose a native `slider` with an opaque `adjustment` field. This includes some counters and picker wheels. Use the observed point or the center of that node, and copy its 64 lowercase hexadecimal digits into `target`. Use the numeric geometry revision from the same observation. The tree's revision string serves a separate purpose.

```json
{"v":2,"id":"step","cmd":"adjust","auth":"<driver>","instance":"<instance>","generation":"<generation>","ticket":"<step>","args":{"revision":2,"x":100,"y":200,"target":"<observed adjustment>","direction":"increment"}}
```

Choose `increment` or `decrement`. The engine checks the current hit and target in a single UI turn. A changed geometry returns `stale_geometry`. A different control, changed value or frame, ambiguous hit, disabled control, covered center, moving screen or partial observation returns `stale_target`. A live pointer conflicts with the action. Secure fields and web elements cannot be adjusted. There is no fallback tap. Tokens are scoped to a native owner and its observed properties. An identical state can produce the same token again. Use the ticket to identify an operation.

In Rust use `Control::adjust(ticket, &tree, index, Adjustment::Increment)` for the center or `Control::adjust_at(ticket, &tree, index, x, y, Adjustment::Decrement)` for a specific point. The index belongs to the observed tree and stays on the client. The receipt records dispatch. An app can ignore a request or stay at a limit. Read the new value and any dependent UI before making another adjustment. Replay the original ticket only to recover its outcome.

### Display accessibility

Use `hello.commands` to check for `look` and `display_setting` and require `hello.fidelity.display_setting` to be `simulated`. Drivers and owners can set one preference with a ticket. Observers can read all four. Use `reduce_motion`, `reduce_transparency`, `bold_text` or `increase_contrast` as the name. The only values are `on`, `off` and `system`.

```json
{"v":2,"id":"a","cmd":"display_setting","auth":"<driver>","instance":"<instance>","generation":"<generation>","ticket":"<change>","args":{"name":"increase_contrast","value":"on"}}
```

The receipt confirms dispatch. A fresh `look` includes `display_settings` with an entry such as `"increase_contrast":{"value":"on","enabled":true}`. The value records the selected mode. The boolean reflects the effective UIKit setting at the time of the read. For `system` either boolean is possible. The existing `reduceMotion` field equals `display_settings.reduce_motion.enabled`. A mode change that preserves the effective value does not produce a second status notification.

The Rust SDK exposes `Control::display_settings()` and `Control::set_display_setting(ticket, name, value)` with `DisplaySetting` and `SettingValue`. On an older engine `Look.display_settings` can be absent. Feature-specific calls then return `unsupported`. A request changes only the current process. A fresh generation follows the system. To establish a visual effect, inspect both the setting and the relevant [app content](visual.md#display-accessibility).

### Accessibility signals

A client can test how an app responds to accessibility services and color filters. Check `hello.commands` for `look` and `accessibility_setting` and verify `hello.fidelity.accessibility_setting` is `simulated`. This group is negotiated independently of the four display preferences. An owner or driver submits one name and a value of `on`, `off` or `system` with a fresh ticket.

```json
{"v":2,"id":"a","cmd":"accessibility_setting","auth":"<driver>","instance":"<instance>","generation":"<generation>","ticket":"<change>","args":{"name":"voice_over","value":"on"}}
```

The eight names are `voice_over`, `switch_control`, `assistive_touch`, `speak_screen`, `speak_selection`, `guided_access`, `invert_colors` and `grayscale`. All roles can read `look.accessibility_settings`. Each entry has a selected `value` and the effective boolean `enabled`. A new generation starts in `system` mode. Resetting a setting follows the current system getter.

Use `Control::accessibility_settings()` and `Control::set_accessibility_setting(ticket, AccessibilitySetting::VoiceOver, SettingValue::On)` in Rust. Older peers can omit `Look.accessibility_settings`. The typed operations return `unsupported` when the capability is unavailable.

These signals affect app queries and in-process notifications. The adapter posts the corresponding UIKit status notification when the effective value changes. Platform notifications can also arrive independently. Re-read the getter in the callback and check the resulting app state. A receipt confirms dispatch only. The adapter does not start assistive services, synthesize speech, restrict the device, route touches through a screen reader or apply a system color filter. See [visual checks](visual.md#accessibility-signals).

### Continuous touch

Use one persistent control connection for a gesture. Generate a fresh `pointer_id` of 32 lowercase hexadecimal characters. Send `begin` with `tap_count` 1 or 2, then zero or more `move` phases and one `end` or `cancel`. All phases carry an in-bounds point in the same geometry revision and a distinct operation ticket. Use `appsim::pointer_id()` and `Control::pointer` in Rust. A double tap consists of a complete single contact followed by a second contact with count 2. Engines without this command can still accept complete gestures.

A stationary move renews the five-second idle timeout without delivering another UIKit movement. The absolute limit is 60 seconds. A held contact permits observations and blocks competing gestures. Another connection cannot take it over even with the same grant. Release with `cancel` on focus loss. Closing the channel, changing the surface or leaving the foreground can cancel an active contact. UIKit completes cancellation on its main queue. After a lost response, check the original ticket and discard the local gesture. Never reconstruct it on a new channel.

### Synthetic capture

Check `hello.supports_camera_png` and `hello.supports_microphone_wav` for engine support and the respective source command in `commands` for installation. A driver selects each source with one ticket. Retrying that ticket reads the receipt. A fresh ticket restarts the source. The simulated app permission is independent of selection.

For both commands supply an absolute canonical `path` to a regular file owned by the engine user, mode 0600, one link, no symlinks in any component, at most 8 MiB. The supervisor transfers bytes privately. The caller can remove the file after completion. Rejected inputs leave the current selection intact.

`camera_source {"source":"png","path":"/private/.../input.png"}` sets source 3. A single PNG (up to 8192 per side and 16 million pixels) is centered and fitted without stretching over opaque black. Both lenses, preview, frames and JPEG use the resulting pixels. The first readable QR is detected once at selection. `{"source":"off"}` selects source 0, opaque black with no QR. An open session continues across changes.

`camera` reports booleans `available`, `authorized`, `running`, `interrupted` and `qr_enabled`, `position` (`none`, `front` or `back`), integer counters `frames`, `photos`, `scans` and integer `source`. A source is a portrait 720 × 1280 test image, blue for 1 or red for 2. Supplying a literal QR payload requires 1–256 UTF-8 bytes with no NUL. Each accepted selection rearms one metadata delivery. A scan counts delivery to the app, which can reject the payload. The camera state response omits the payload. A screenshot, video, accessibility tree or the app's own files can still contain it.

The adapter targets one AVFoundation session, a preview layer, BGRA frames, JPEG photos and QR metadata. The camera provides no audio track, flash, RAW capture or physical devices. Use only test data. This is an optional app-process adapter for trusted test builds.

The preview defaults to portrait at 90 degrees. A client can set a cardinal angle of 0, 90, 180 or 270 degrees on its preview connection, or use the corresponding legacy orientation. Explicit mirroring reflects the preview horizontally. Automatic mirroring follows the lens when enabled. Preview transforms are independent of still capture. Pixel buffers and default photos retain the 720 × 1280 portrait source.

For a simulated device, `AVCaptureDevice.RotationCoordinator` reports 90 degrees in portrait, 0 in landscape right and 180 in landscape left. Changes to the preview and capture angles generate KVO notifications on the main thread. Without a preview layer the preview angle stays zero. The app chooses which angles to apply. A legacy still connection using `videoOrientation`, or one explicitly rotated away from 90 degrees, produces 1280 × 720 sensor pixels with EXIF orientation so clients can crop before rotating. Setting the still connection’s `videoRotationAngle` to 90 restores upright pixels.

Changing a lens inside a configuration transaction holds the previous preview until commit. A new attachment invalidates pending work on the old attachment. The QR region uses the rendered modules, excluding the white margin. A region that only crosses the margin does not consume the current QR event. The [camera checks](../../tests/camera_extended.py) verify these behaviors by reading preview pixels, photo dimensions and projected metadata.

### Synthetic microphone

Check `hello.synthetic_microphone`, `hello.fidelity.microphone` equal to `simulated` and `microphone` in `commands` together. A missing flag on a legacy engine means the feature is unavailable. A read takes no arguments or ticket. Its fields include `source` (tone, wav, silence or off), `repeat` (boolean), `recording` (boolean), `completed` (unsigned count of successfully published recordings this generation) and `sequence`. A paused recorder reports false. The public read returns no audio or destination. Read `permissions` separately.

`microphone_source {"source":"wav","path":"/private/.../input.wav","repeat":true}` accepts RIFF PCM mono, 16-bit signed little endian at 48000 Hz. Repeat defaults to false and the remainder after EOF is silent. Silence and off both deliver zeros. Tone restores the initial diagnostic signal. Selecting during recording preserves previous samples and starts the new segment at zero.

One `AVAudioRecorder` can own the source, including while paused. Start requires a simulated microphone grant. The recorder accepts mono signed 16-bit little-endian linear PCM at 48 kHz or 16 kHz (every third source sample), with interleaved samples. Generated ExpoAudio recording names resolve to the private temporary directory via the returned recorder URL. The destination must be a direct, non-hidden `.wav` file URL in the app's temporary directory. Each generation tracks up to 16 output names. Existing files are refused unless the recorder published the same private file in this generation. Recording starts at sample zero of the selected input. Meter values use at most the last 50 ms. Pauses exclude elapsed time. Stop and the 60-second limit finalize a complete WAV. Revoking or resetting permission discards the in-progress take. A new grant requires a new start.

The adapter simulates session category and activation for this flow. Scheduled recording, alternative codecs, physical routing, live speech recognition and general audio-engine input are outside this profile. Speech availability reports false. Playback is outside the test contract. The [fixture](../../tests/microphone.py) and [wave checks](../../tests/microphone_wave.py) exercise the level meter, permission changes, file identity and sample format.

### Accessibility announcements

Look for `capture_announcements: true`, `announcements` in `commands` and `fidelity.announcements` equal to `partial` in `hello`. All three are absent when collection is off. A reader must also have `can_drive: true`. The read takes no ticket. With the Rust SDK, set `LaunchOptions.capture_announcements` to `Some(true)` and use `Control::announcements(after, limit)`.

Start `after` at zero. The unsigned cursor is exclusive. Keep a separate cursor per reader and generation. The optional `limit` is 1–16, default 16. The result contains `sequence`, `partial: true`, `oldest` (zero if empty), `next`, `more`, `overwritten`, `expired` and `entries`. Each entry has a positive `id`, `elapsed_ms` since capture started, `text` and `truncated`. Read from `next` while `more` is true. A page with no entries preserves the supplied cursor. Duplicate posts get distinct IDs. The two loss counts are cumulative for the generation. Check for a gap between the requested cursor and the oldest retained ID.

The process retains up to 64 posts for 60 seconds. A post contributes plain text from a string or attributed string, cut at a UTF-8 scalar boundary within 512 bytes. Empty or invalid prefixes are omitted. This captures observed calls to post an announcement. A queued, interrupted or never spoken announcement can still appear. A changed label or a live region may produce no post. The engine does not enable VoiceOver or monitor host speech.

Treat these strings as sensitive. A post can contain app data even when the accessibility tree hides a secure field. Reading neither consumes entries nor extends retention. History and receipts omit the content. An explicit client read or serialization can outlive the ring.

### Output events

`console` takes an exclusive unsigned cursor `after` (default 0) and a page size `limit` (1–64, default 64). The reply includes `partial: true`, the minimum `level`, `oldest`, `next`, `more`, cumulative `overwritten` and `expired` counts and `entries`. Keep the cursor per generation. An empty page preserves the supplied cursor. The ring retains at most 256 entries for 60 seconds.

Only complete lines written to the app's standard output or error streams participate. By default their inferred levels are `info` and `error` respectively. An explicit line `APPSIM <level> <code>` can report `ready`, `action`, `warning`, `failure` or `sample`. Other text is redacted. Each entry contains an ID, elapsed milliseconds, source, level, inference flag, event code and truncation flag. No general text, host system logs or backtrace are forwarded. Long lines, buffering and nonblocking pipe pressure can lose information. Use the observed events as positive evidence only.

### Capture and video

Rust clients can use `Control::wait_for_stable_screenshot(scale, quiet, timeout)` to receive a `Capture` from a quiet interval. This read-only SDK operation needs `tree` and `shot`. It compares the complete PNG bytes at the requested scale, the tree revision, nodes and geometry. It discards a sequence on motion, a transition, a partial tree or an inconsistent observation. A final tree confirms the last sample. Choose a positive quiet interval shorter than the total timeout. Both use the same elapsed time budget. If the screen keeps changing, the operation returns `deadline`. It never substitutes an intermediate image.

This wait samples the app's surface. A caret, video or animated indicator can prevent a match. Pixel changes between samples and after the last observation are still possible. The single-shot APIs and `settle` remain available when a test needs the current frame or a stationary accessibility tree alone.

A screenshot is opt-in. Accept a contiguous sequence of envelopes with `index` starting at zero and `chunk` containing at most 65,536 base64 characters. Concatenate chunks for the same correlation ID and target. The final `ok` includes decoded `length`, lowercase `sha256`, `geometry`, `scale` and `sequence`. Require a valid PNG, dimensions matching the point extent times the requested scale, exact length and digest. Discard interrupted, reordered or oversized captures. The CLI takes no output path. If saving an image, the client chooses its own private destination and publishes only a fully verified file.

The stream starts with a JSON success containing `codec` equal to `h264`, `format` equal to `annexb`, `pixels`, `points`, `scale` and `fps`. Each frame has a little-endian 32-bit byte count, one key-frame byte (0 or 1), a little-endian 64-bit floating capture time in seconds, then the Annex B bytes. The timestamp is finite and nonnegative. The frame body starts with `00 00 00 01` and contains at least five bytes. Require an initial key frame and process fresh parameter sets after resizing. Static screens may send no bytes. Use a separate control connection for health. The Rust SDK exposes `Control::video(fps, scale)` and preserves binary bytes buffered with the JSON header. Its idle wait ends when the first byte arrives. A single two-second read budget then covers the entire frame. EOF ends the stream. Reconnect through a new hello. An encoder supports one active viewer and one pending reconnect. Excess subscriptions can return `busy`.

If `hello.commands` includes `app_rate`, use `Control::app_rate(n)` or send `app_rate` with `{"fps":30}` even without video. A new instance starts at 0 (normal). To start capped, supply integer `app_rate` on `launch` or `relaunch` (`LaunchOptions::app_rate`, CLI `--app-rate 30`). Only 0 and 30 through 60 are accepted. Invalid values return `invalid_request` without changing the limit. Read the current value in management `status.app_rate`. Reconnecting, subscribing and closing video preserve it. Relaunch inherits the last acknowledged rate unless given an explicit override. The client chooses when to change it.

The limit coalesces main-thread `setNeedsDisplay` and `setNeedsDisplayInRect:` requests per attached UIView with an app-provided `drawRect:`. The first request after idle goes straight through. Pending damage is combined and sent within one requested interval plus main queue scheduling, even when updates stop. This is a ceiling on those requests, not a guaranteed presentation rate. Display link callbacks, maximum screen refresh, event delivery and timers keep their original timing. UIKit controls, direct layer draws, Core Animation commits and render-server animations, Metal and framework-driven transforms (including React Native) can still run at full speed.

If `hello.commands` includes `stream_rate`, call `Control::stream_rate(n)` after the stream header. A positive value caps capture at the lower of that rate and the original subscription rate. Zero restores the original rate. The setting applies to the current producer only. An idle request is acknowledged and has no effect on future subscriptions. Changes preserve the decoder reference chain. An in-flight frame can still arrive. Input can shorten idle waits within the cap. Observations leave the schedule alone. Sampling continues on quiet screens so a final change can arrive without further input.

The producer waits up to one second for the encoder at startup and after rotation. After delivering a frame it allows 250 ms for the next encoder completion. If that wait expires, it gives the first recovery attempt 500 ms and the final attempt one second. These limits apply to the callback wait alone. On timeout the producer discards the frame before writing any bytes. It resets the encoder and captures a fresh key frame with new parameter sets, even if the screen has stopped changing. The third timeout without an intervening successful frame ends the subscription. A write failure or invalid packet ends it immediately. Readers must accept new parameter sets at the same resolution.

When `hello.commands` includes `stream_status`, observers and drivers can call `Control::stream_status()` without requesting video or waking an idle encoder. The result covers the current or most recent producer in this app process. No frame content or event log is retained. The state starts at `idle` with all counters zero. A new producer increments `subscription`, resets the other counters and sets `state` to `running`. Rotation and encoder recovery preserve the subscription. Compare the subscription before attributing a final state to an earlier connection.

| Field | Meaning |
| --- | --- |
| `frames`, `keyframes` | Complete packets written to the local socket and the subset containing key frames. The receiver may still be reading. |
| `unchanged` | Captures skipped because visible pixels match the previous delivered frame. Older producers omit this counter. |
| `capture_misses`, `dropped` | Failed capture attempts and explicit encoder drops. Unchanged images count toward neither total. |
| `timeouts`, `restarts` | Expired encoder waits and resulting resets. Rotation is excluded. |
| Terminal `state` | `reader_closed`, `setup_failed`, `no_frames`, `encode_failed`, `encode_timeout`, `invalid_frame` or `write_failed`. A reader closing during a write may produce `write_failed`. |

The supervisor admits up to eight concurrent live exchanges and four separate management exchanges. When all four management workers are occupied, the management listener can still process one short owner `stop` request at a time. Its read and successful reply share 200 ms. It checks the generation and grant in memory. A renewal cannot use this capacity and receives `busy`. This budget excludes CLI startup and the preceding registry lookup. The UI queue holds at most 32 pending jobs and processes one at a time. One capture runs at a time. Tree replies are bounded to 4 MiB and PNGs and individual video frames to 16 MiB. The video bridge allows two seconds to finish reading a frame once it starts and another two seconds to write it. It monitors viewer disconnects even when the image is static. Keep timeouts on consumer reads and writes. Close a blocked bridge instead of queuing unbounded work.

## Failure and retention

| CLI status | Meaning and examples |
| --- | --- |
| 0 | Successful management reply or normal end of a control session. Individual live errors arrive in JSON. |
| 2 | Invalid or unsupported request, malformed message, incompatible major or unsupported build. |
| 3 | Access or state conflict such as `denied`, `busy`, `expired`, `stale_generation`, `stale_geometry` or `stale_target`. |
| 4 | Deadline, disconnect, UI stall or `outcome_unknown`. Query the original operation before taking any further action. |
| 5 | Engine or storage failure, including `unsafe_storage` and `cleanup_blocked`. Preserve state and inspect recovery evidence. |

Unused reservations expire in five minutes or at reboot. Completed operation receipts, prior generations and disposal records have a 24-hour retention window. Maintenance runs on reservation, so deletion can occur later. Current retained instance data persists until explicit disposal. A transient owner lock, parent lock and pre-publication lock can remain as empty files until the associated record expires. The private SQLite registry and its directories persist. Live sockets and peer metadata must be absent after successful cleanup.

History is off by default. When enabled at launch it contains only time, stage, health, cleanup and revision. The budget is 60 seconds and at most 4 MiB including room for the envelope. Reads, writes and maintenance enforce age limits. Event times use wall-clock milliseconds. Relaunch clears old diagnostic events. Disposal deletes the instance's event history. Minimal recovery facts have a separate lifetime. Raw screens, typed text, app logs and owner credentials do not belong in these records.

Cloning transfers independent app files and remaps preference domains. Temporary files, caches and saved window state are omitted. Simulated permissions and simulated keychain files require separate explicit inclusion. Other app data can itself contain sensitive information. A copied credential says nothing about server-side validity, revocation or account independence.
