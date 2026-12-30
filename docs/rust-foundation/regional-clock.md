# Test dates and time zones

The [viewer clock](tools.md#show-the-instance-time) follows these changes. Query `geometry.visual.statusBarTime` through the standalone `geometry` read for the display value. A client can refresh a still screen without injecting input or requesting a new screenshot.

Use the regional clock to exercise date boundaries, local formatting and
daylight saving changes in an offline iOS Simulator build. Each app process
starts on real time in its inherited zone. The overrides disappear with
that process. Host settings and other instances stay independent.

## Enable the clock

Launch with `offline: true` and `simulated_clock: true`, or pass
`--offline --simulated-clock` to `appsim run`. The feature defaults to off.
Wait for interactive health. Check that [control v2](protocol.md) `hello`
reports both flags and `can_drive` as true, lists `regional_clock` and
`set_regional_clock` exactly once and reports
`fidelity.regional_clock` as `foundation`. Both commands require an
owner or driver grant.

## Reproduce a spring-forward transition

Each row shows the full `args` object. Reserve a new ticket for each write.
Omit the ticket on reads. Check the app's own display or accessibility tree
after each change.

| Command | Arguments | Expected result |
| --- | --- | --- |
| `set_regional_clock` | `{"mode":"fixed","unix_ms":1710053999123,"time_zone":"America/New_York"}` | March 10, 2024 at 01:59:59.123 local time |
| `regional_clock` | `{}` | Offset of −18,000 seconds |
| `set_regional_clock` | `{"mode":"fixed","unix_ms":1710054000123}` | 03:00:00.123, one second later |
| `regional_clock` | `{}` | Offset of −14,400 seconds |
| `set_regional_clock` | `{"time_zone":"Asia/Kolkata"}` | 12:30:00.123 at the same instant |
| `set_regional_clock` | `{"mode":"running","unix_ms":1710054000123}` | Advance at normal speed from that instant |
| `set_regional_clock` | `{"mode":"real","time_zone":"system"}` | Restore real time and the inherited zone |

An initial write returns a receipt such as `{"dispatched":true,"sequence":16}`.
Recover a lost reply using the same ticket under the [operation rules](protocol.md).
Replaying that ticket leaves the current clock untouched. A read after the
second write above can return the following snapshot.

```json
{"mode":"fixed","unix_ms":1710054000123,"time_zone":"America/New_York","offset_seconds":-14400,"sequence":19}
```

`sequence` identifies the request. `offset_seconds` is the signed difference
from UTC at the reported instant. `time_zone` contains the requested identifier
or the literal `system`. Foundation can display an equivalent identifier such
as `GMT` for `UTC`.

## Input rules

- Set the mode, the time zone or both. An omitted property keeps its previous
  value. Changing only the zone preserves a running clock's anchor.
- `real` omits `unix_ms`. Both `fixed` and `running` require integer Unix
  milliseconds from 0 through 7258118399999, inclusive. A running clock uses
  elapsed monotonic time since dispatch and stops at the upper bound.
- Use `system`, `GMT`, `UTC` or a slash-separated identifier supported by
  Foundation. The maximum length is 64 ASCII characters. Each component
  starts with a letter and can contain letters, digits, `_`, `-` or `+`.
- Empty writes, unexpected fields, invalid anchors and unknown zones fail
  with `invalid_request`. The engine validates a combined request before
  applying either property.

Rust clients can use `Control::regional_clock()` and
`Control::set_regional_clock(ticket, clock, time_zone)`. Pass
`Some(appsim::regional_clock::ClockSetting::Fixed { unix_ms: 1710053999123 })`
and `Some("America/New_York")` for the first write. Use `None` for an
unchanged property.

## Coverage and limits

The adapter handles direct calls from the app bundle to Swift `Date()`,
`Date.now`, Objective-C `NSDate` creation and the tested reference-time
and relative-time accessors. Swift calls use Foundation's ABI entry points.
Inlining, indirect calls through other runtimes and framework-internal clock
reads can bypass the adapter. The clock does not cover JavaScript, WebKit
subprocesses, POSIX realtime or server timestamps.

The zone uses the app process's `TZ` environment and refreshes Foundation's
system time zone. A zone change posts `NSSystemTimeZoneDidChangeNotification`.
Clock updates post `UIApplicationSignificantTimeChangeNotification` on the
main queue. Newly read calendars, time zones and date formatters can reflect
the change. Existing values and app caches can retain their earlier settings.
An app using an explicitly selected zone keeps that selection.

Elapsed timers, dispatch deadlines, uptime and engine leases keep advancing.
Freezing the displayed time does not pause execution. Scheduling an absolute
date against a real system clock can still trigger early or late.

## Verify locally

On a supported Mac, run these commands from the checkout.

```sh
fixtures/RegionalClock/build.sh
cargo build
cargo test --lib regional_clock
python3 tests/regional_clock.py
```

The fixture reads Swift and Objective-C dates, local formatting, time zone
offsets, POSIX realtime and monotonic uptime after an 80 ms dispatch delay.
The integration tests exercise the transition above, reset, running time,
ticket replay, driver access, malformed requests and two independent instances.
