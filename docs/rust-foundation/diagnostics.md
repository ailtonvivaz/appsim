# Inspect a running app

Use process samples to distinguish a busy app from a blocked main queue. Read structured events to correlate a slowdown with an app action. Both features are local to one app generation and disabled by default.

## Start a session

1. Follow the [client protocol](protocol.md) to launch a trusted simulator build with `offline: true` and `diagnostics: true`. A configured loopback exception is compatible with these settings.
2. Wait for interactive health. Check that control v2 `hello` reports `offline` and `diagnostics` as true, `fidelity.diagnostics` as `process_sample`, and both `diagnostics` and `diagnostic_logs` in `commands`.
3. Use an owner or driver credential. Both commands are reads. Omit tickets and geometry revisions. Discard prior samples and cursors on every generation change.

Control reads run on a worker. They can still respond while the app's main thread is blocked. A request already waiting on another operation, a suspended process or a terminated app can prevent a read from completing. After exit, an owner can request `diagnostic_report` through the [management protocol](protocol.md). Live event pages are held only in the process.

## Read a process sample

Send `diagnostics` with `{}`. A sample taken during a main queue delay could look like this.

```json
{
  "sequence": 29,
  "elapsed_ms": 4250,
  "cpu_user_us": 173821,
  "cpu_system_us": 29080,
  "resident_bytes": 86855680,
  "footprint_bytes": 56426496,
  "frame_source": "display_link",
  "frame_ticks": 188,
  "frame_window_ms": 1000,
  "frame_window_ticks": 17,
  "main_state": "stalled",
  "main_delay_ms": 716,
  "stalls": 1,
  "longest_stall_ms": 716
}
```

| Fields | How to interpret them |
| --- | --- |
| `sequence` and `elapsed_ms` | The control read sequence and milliseconds since diagnostics started. The monotonic clock excludes host sleep and ignores simulated wall time. |
| `cpu_user_us` and `cpu_system_us` | Cumulative process CPU time in microseconds. Add the two deltas between readings, then divide by ten times the positive elapsed millisecond delta. A fully occupied core measures 100%. Concurrent threads can exceed 100%. |
| `resident_bytes` and `footprint_bytes` | Mach task resident size and physical footprint at sampling time. The measurements overlap. Each covers the app process, including the injected agent and excluding separate helper processes. |
| `frame_source` and `frame_ticks` | The total number of `CADisplayLink` callbacks observed on the main run loop. A callback can occur without new content. A hidden or inactive window may receive no callbacks. |
| `frame_window_ticks` and `frame_window_ms` | Count of up to 256 callbacks in the last second, shortened at startup. Multiply the count by 1,000 and divide by a positive window length to estimate callback frequency in Hz. App render rate, presented frames, dropped frames and stream encoder throughput remain unknown. |
| `main_state` and `main_delay_ms` | `starting` precedes the first response. `responsive` means the last probe completed and no current probe has exceeded the threshold. `stalled` means a probe has waited at least 500 ms. The delay is the age of the pending probe or the last completed latency. |
| `stalls` and `longest_stall_ms` | Number and longest duration of distinct delayed probes, including the current one. A worker submits at most one outstanding probe at a nominal interval of 100 ms. A delay alone cannot identify its cause. |

The probes and display link add overhead. Compare readings from runs with the same options. Rust clients can use `Control::diagnostics()`, `Diagnostics::cpu_percent_since` and `Diagnostics::display_link_hz`.

## Read structured events

Send `diagnostic_logs` with `{}` to start at the oldest retained event. All arguments are optional. To fetch at most eight warnings or more severe events after ID 41, send `{"after":41,"limit":8,"level":"warning"}`. An example response follows.

```json
{
  "sequence": 30,
  "partial": true,
  "level": "warning",
  "oldest": 1,
  "newest": 45,
  "next": 45,
  "more": false,
  "overwritten": 0,
  "expired": 0,
  "entries": [
    {"id":42,"elapsed_ms":3301,"source":"app","level":"warning","event":"network_retry"},
    {"id":44,"elapsed_ms":4034,"source":"agent","level":"warning","event":"main_stalled"}
  ]
}
```

- `level` is a minimum severity. The order is `debug`, `info`, `warning`, `error`, `fault`. The default is `debug`.
- `limit` ranges from 1 through 64 and defaults to 64. The unsigned `after` cursor is exclusive and defaults to zero.
- Use `next` as the next `after`. While `more` is true it points to the last returned event. Otherwise it advances past every inspected event, including filtered events, and never moves backward. Reset the cursor to review a different severity.
- Event IDs start at one. `oldest` is zero when no records remain. `newest` is the most recently assigned ID. Reads consume nothing. The ring retains up to 256 entries for less than 60 seconds. `overwritten` and `expired` count all evictions since installation, including previously read events.
- `partial` is always true. The agent reports `installed`, `main_ready`, `became_active`, `entered_background`, `memory_warning`, `main_stalled` and `main_recovered` when observed. Other events require explicit app instrumentation.

Rust clients can use `Control::diagnostic_logs(after, limit, level)` with `appsim::ConsoleLevel`. The returned `appsim::diagnostics::DiagnosticEvent` values have fixed English messages via `message()`. Clients can localize each code independently.

## Emit a test event

An instrumented app can post a process-local notification using Foundation. The channel uses a nil object and exactly two string fields.

```swift
NotificationCenter.default.post(
    name: Notification.Name("AppsimDiagnosticEvent"),
    object: nil,
    userInfo: ["level": "warning", "event": "network_retry"]
)
```

The accepted app codes are `ready`, `action`, `network_started`, `network_completed`, `network_retry`, `network_failed`, `storage_read`, `storage_write`, `validation_failed`, `render_completed`, `operation_cancelled` and `failure`. Each accepted event stores only the code, severity, origin, local ID and elapsed time. Unknown codes, extra fields, malformed values and attempts to submit agent-only codes through this channel are dropped. App events are self-reported. Use synthetic data and trusted test builds.

Diagnostics leave the separate `console` opt-in and its redaction rules unchanged. Neither diagnostic read accepts a raw mode or returns console lines, notification payloads, exception reasons, stack text, URLs or file paths.

## After exit

The owner can call [`diagnostic_report`](tools.md#interpret-an-exit) with empty arguments after the process exits. It projects bounded lifecycle evidence. Use the separate live log and metric commands before exit to collect any additional observations you need.

## Acceptance checks

Build the diagnostics fixture with `fixtures/Diagnostics/build.sh`. After building the engine, run `python3 tests/diagnostics.py`. The suite checks that disabled and observer reads fail, malformed payloads stay private, filtering and pagination preserve every match, and a second generation starts with an independent buffer. It exercises CPU and memory, checks callback provenance, blocks the main queue for two seconds and confirms one stall followed by recovery. Its final failure scenario terminates only the fixture process by signal and checks the supervisor's exit metadata.
