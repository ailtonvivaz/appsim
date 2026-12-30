# Test foreground notification delivery and taps

Use this feature to verify how a running iOS app handles an order update, a message or another in-app route. The app receives the standard `UNUserNotificationCenterDelegate` callbacks. All delivery state stays in the app process. The adapter never contacts APNs, registers a device, posts a system notification, plays a sound, sets a badge or changes host authorization.

## Run a scenario

1. Follow the [client protocol](protocol.md) to launch a trusted Simulator build with `offline: true` and `synthetic_notifications: true`. Opt in again on each relaunch.
2. Wait for interactive health. Check that control v2 `hello` advertises both launch flags, `fidelity.user_notifications: "simulated"`, `can_drive: true` and all three commands below. Each command requires owner or driver access, including the read.
3. Keep the app in the simulated foreground. Set its simulated permission with `permission` and `{"name":"notifications","value":"granted"}`. Finish any pending permission prompts. An undetermined, denied or provisional grant blocks this scenario.
4. Read `user_notifications`. Check `authorized`, `can_present` and `can_respond`. The capability flags describe the current delegate's methods independently of its grant.
5. Send `deliver_notification` with a fresh ticket. Wait for `presented` on the next delivery. Send `respond_notification` with that ordinal and a separate ticket. Wait for `responded` and verify the app opened the expected screen or updated its accessibility tree.

| Command | Complete example arguments | Effect |
| --- | --- | --- |
| `user_notifications` | `{}` | Read the latest status without a ticket. |
| `deliver_notification` | `{"title":"Order","body":"Ready","data":{"route":"orders/42"}}` | Call `userNotificationCenter:willPresentNotification:withCompletionHandler:`. |
| `respond_notification` | `{"delivery":1}` | Call `userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:` for the default action on this delivery. |

The app receives the title and body through `request.content` and the data map through `request.content.userInfo`. The response uses the same notification request and `UNNotificationDefaultActionIdentifier`. The delivery identifier below belongs to the test protocol. The app sees an independent request identifier.

```json
{"authorized":true,"can_present":true,"can_respond":true,"delivery":1,"state":"presented","sequence":17}
```

The positive `sequence` identifies a single read. The `delivery` counter starts at zero for each generation and increases once per delivery. A tap requires the exact presented ordinal, between 1 and 9007199254740991. A new delivery replaces the previous item. Serialize deliveries for each generation when multiple drivers share an app.

## States and recovery

| State | Meaning |
| --- | --- |
| `idle` | No delivery in this generation. |
| `presenting` or `responding` | Waiting for the delegate's completion. A competing delivery or tap returns `conflict`. |
| `presented` | The app selected banner, list or legacy alert presentation. One synthetic tap is available. |
| `suppressed` | The app declined visual presentation or removed the delivered item from its local center. |
| `responded` | The app completed the default action. |
| `expired` | The callback missed its 30-second deadline. |
| `revoked` | A permission change invalidated a pending or presented item. Regranting access cannot restore it. |
| `exception` | The delegate threw an exception before completing the callback. |

Only the first completion for the current phase and ordinal takes effect. A successful mutation returns a dispatch receipt. Observe the app separately for the effect of asynchronous work. For a lost receipt or `outcome_unknown`, reconcile the original ticket using the [operation rules](protocol.md). Replaying the same operation cannot invoke the delegate twice. A stale, removed, suppressed or already answered delivery returns `conflict`. A missing delegate method returns `unsupported`.

## Payload and coverage

The title and body are required strings limited to 128 and 1024 UTF-8 bytes respectively. At least one must contain non-whitespace text. `data` is a required object with up to 64 string pairs. Keys must be nonempty, contain no control characters, fit in 128 bytes and differ from `aps`. Text values exclude NUL. The complete compact JSON arguments must fit in 4096 bytes. Unknown fields and malformed values return `invalid_request`.

Status and ticket receipts contain no notification content. The app can display, log or persist any data it receives. Use synthetic test values. Only the latest eligible delivery remains available to the local center. This feature covers neither background wakeup nor cold launch, custom actions, extensions, scheduling or system notification UI. For silent background fetch callbacks, use `background_notification` and `notification_status` separately.

Rust clients can use `Control::user_notifications`, `Control::deliver_notification` and `Control::respond_notification` with `appsim::user_notifications::{UserNotifications, UserNotificationState}`.

## Acceptance checks

| ID | Observable result |
| --- | --- |
| UN-01 | An offline launch without the flag omits the commands. An observer cannot read or dispatch. A separately granted driver can read. |
| UN-02 | The sample's order label changes from “Received Order Ready orders/42” to “Opened Order Ready orders/42” exactly once, even under ticket replay. |
| UN-03 | A sibling app stays idle. A relaunch preserves only the permission. Revocation, replacement, removal and suppression invalidate the earlier tap. |
| UN-04 | A delayed, duplicate or expired callback cannot alter a newer delivery. A thrown exception leaves the next delivery usable. |
| UN-05 | Invalid payloads never reach the app. The sample's test value is absent from status, replay receipts and the operation registry. |

Build the sample with `fixtures/UserNotifications/build.sh` and run `python3 tests/user_notifications.py` against a local engine build. The expiry test waits for the real callback deadline.
