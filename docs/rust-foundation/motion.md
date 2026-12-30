# Test motion input and shake gestures

Use a trusted iOS Simulator build. Launch with `offline: true` and
`synthetic_motion: true`, or pass `--offline --synthetic-motion` to the CLI.
Set both flags again on relaunch. Each enabled app process starts with empty
sensor samples, no active subscriptions and zero shakes. The app's simulated
motion permission follows the instance's normal permission persistence rules.

Wait for interactive health and check the [control v2 handshake](protocol.md).
Expect `offline`, `synthetic_motion` and `can_drive` to be true,
`fidelity.motion` to be `simulated` and each command below to appear once.
An owner or driver grant is required even for the read. Hide these controls
when the engine omits the capability.

## Control v2

These examples show the complete arguments. Use the usual instance,
generation and grant in the request envelope.

| Command | Example arguments | Ticket | Effect |
| --- | --- | --- | --- |
| `motion` | `{}` | Omit | Inspect the current input, grant, subscriptions and shake count. |
| `set_motion` | `{"acceleration":[0,0,-1],"rotation_rate":[0,0.5,0]}` | Reserve | Publish one or both vectors at the same instant. |
| `shake` | `{}` | Reserve | Send one UIKit shake to the key window's first responder. |

Each vector has exactly three finite JSON numbers in device x, y, z order.
The inclusive per-axis limits are −16 to 16 g for `acceleration` and −100 to
100 rad/s for `rotation_rate`. Omit a vector to leave its value and timestamp
unchanged. Empty updates, nulls, booleans, strings, extra keys and out-of-range
values produce `invalid_request`. A malformed pair changes neither sample.

A read after the example update might return the following.

```json
{
  "permission": "granted",
  "acceleration": [0, 0, -1],
  "rotation_rate": [0, 0.5, 0],
  "accelerometer_active": true,
  "gyro_active": false,
  "shakes": 0,
  "sequence": 17
}
```

A vector is `null` until supplied. Each active flag means at least one manager
has started that stream with a current grant. A driver can supply values before
the app subscribes. The read itself never requests permission or starts a stream.

Each successful mutation returns `{"dispatched":true,"sequence":18}` with
its own sequence. Check the app's UI separately for asynchronous effects.
After losing a reply, query the original operation ticket. Submitting a fresh
ticket would inject a second event.

## What the app receives

- **Permission.** Starting updates with `NSMotionUsageDescription` and an
  undetermined grant requests the simulated motion permission. A driver can
  also use `permission` with `{"name":"motion","value":"granted"}`.
  While `denied` or `undetermined`, `set_motion` returns `conflict`, both
  active flags are false and polling returns nil. Revoking the grant or
  resetting permissions clears cached and queued samples. Existing
  subscriptions wait for fresh values after a new grant.
- **Core Motion.** Each `CMMotionManager` supports polling and handler-based
  accelerometer and gyroscope updates. A pair shares a boot-relative timestamp.
  Handlers run on the app's chosen operation queue. A slow or suspended queue
  keeps the latest pending value for each stream. An app can stop, replace or
  release a subscription without affecting another manager. Already executing
  callbacks can finish. The interval properties round-trip as preferences.
  Driver publications determine sample timing.
- **UIKit.** A shake delivers `motionBegan` and `motionEnded` with the same
  motion event and shake subtype. It needs no sensor permission and changes
  neither vector. A missing first responder produces `no_focus`. The shake
  counter records completed pairs even if the app ignores them.

This adapter supplies synthetic `CMMotionManager` data inside one process.
It disables the manager's magnetometer and fused device-motion streams.
It provides no sensor noise, heading, attitude, hardware calibration,
continuous sampling, pedometer data or physical device orientation changes.
The independent Reduce Motion accessibility setting has no effect on it.

## Rust and sample checks

Set `options.tools.synthetic_motion = true` and `options.offline = Some(true)`
on your Rust `LaunchOptions`. Read the state with `Control::motion()`.
Inject a sample with `Control::set_motion(ticket, acceleration, rotation_rate)`
or a gesture with `Control::shake(ticket)`. Each vector is an
`Option<[f64; 3]>`. Use `None` to omit that vector.

The [sample app](../../fixtures/Motion/main.m) verifies the manager adapters
before creating any manager. The [integration checks](../../tests/motion.py)
read its accessibility values to verify queued callbacks, independent
polling, shared timestamps, permission changes, shake routing and replay.

```sh
bash fixtures/Motion/build.sh
APPSIM_CLI="$PWD/target/debug/appsim" python3 -B tests/motion.py
```
