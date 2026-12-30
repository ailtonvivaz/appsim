# Test an app's biometric prompts

Use this feature with a trusted, offline iOS Simulator test build. It exercises how the app handles a LocalAuthentication result. Every sensor, enrollment and response exists only in the running app process. A simulated match provides no proof of identity.

## Start a test

1. Follow the [client protocol](protocol.md) to inspect the bundle, reserve a ticket and launch with both `offline: true` and `synthetic_biometrics: true`. The CLI flags are `--offline --synthetic-biometrics`. The feature defaults to off.
2. Wait for interactive health. Verify control v2 `hello` reports both flags and `can_drive` as true, `fidelity.biometrics` as `simulated` and all three commands below exactly once. A client should hide these controls when the capability is absent.
3. Choose a sensor and enroll it. Use the app's own UI to initiate an evaluation. Read the pending prompt, send a response and check the app's UI after its callback runs.

Opt in again on relaunch. Each enabled process starts with Face ID selected, no enrollment, zero failures and no prompt. Changing enrollment resets failures and clears lockout, including when reapplying the same selection. An unavailable sensor requires `sensor: "none"` and `enrolled: false`.

## Control v2

The examples show the entire `args` object for each command. Ordinary instance, generation and grant checks apply to the request envelope. All three commands require an owner or driver grant, including the read. Reserve a separate ticket for each change.

| Command | Example arguments | Result |
| --- | --- | --- |
| `biometrics` | `{}` | A state snapshot. Omit the ticket. |
| `biometric_enrollment` | `{"sensor":"touch_id","enrolled":true}` | Select `face_id`, `touch_id` or `none`. Returns `conflict` during a pending evaluation. |
| `biometric_response` | `{"prompt":3842,"outcome":"match"}` | Resolve the specified pending evaluation once. |

An example snapshot while the app awaits an answer follows.

```json
{"sensor":"touch_id","enrolled":true,"locked_out":false,"failures":1,"prompt":3842,"sequence":17}
```

`sequence` identifies the read. Only `prompt` identifies the outstanding evaluation. It is zero when idle and a positive integer through 9007199254740991 while active. Use the value from this app generation. A missing, resolved or replaced target yields `stale_target` for a previously valid ID. Zero is invalid in a response. Never substitute the newest prompt after a stale response.

| Outcome | App callback | Failure count |
| --- | --- | --- |
| `match` | Success, no error | Reset to zero |
| `non-match` | `LAErrorAuthenticationFailed` on attempts one through four, then `LAErrorBiometryLockout` | Increase by one up to five |
| `cancel` | `LAErrorUserCancel` | Unchanged |
| `lockout` | `LAErrorBiometryLockout` | Set to five |

Successful changes return a dispatch receipt. After a lost reply, recover the original ticket using the [operation rules](protocol.md). A replay cannot deliver a second callback. Wait for an observable change in the app before asserting the result. The snapshot excludes prompt text, callback contents and any credential data.

Rust clients can use `Control::biometrics`, `Control::biometric_enrollment` and `Control::biometric_response` with `appsim::biometrics::{BiometricSensor, BiometricOutcome}`.

## Coverage and limits

The adapter handles `LAContext` preflight, biometry type, policy evaluation, interaction suppression and invalidation. It models biometric-only evaluation for both the biometric and general device-owner policies. Unavailable, unenrolled and locked sensors fail immediately without creating a prompt. A noninteractive context receives `LAErrorNotInteractive`. Invalidating or releasing a pending context completes it with `LAErrorAppCancel`. Reusing an invalidated context yields `LAErrorInvalidContext`. A competing evaluation receives `LAErrorSystemCancel` and leaves the original prompt intact.

This is an app-local callback simulation. No host biometric request, passcode fallback, credential storage, system enrollment change or system prompt UI is part of the flow. Domain state, companion devices, access-control evaluation and authentication reuse are unsupported. The separate simulated Keychain store ignores authentication controls. A synthetic result cannot authorize access to a protected host item. Test Keychain protections separately on appropriate hardware.

## Verify with the guarded sample

The fixture checks for the injected test adapter before creating an authentication context. When disabled it renders an inert screen. The integration suite checks the fixture's result, sensor and callback count through the accessibility tree, including replay, stale IDs and concurrent instances.

```sh
bash fixtures/Biometrics/build.sh
APPSIM_CLI="$PWD/target/debug/appsim" python3 -B tests/biometrics.py
```
