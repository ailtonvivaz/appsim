# Test an app against a virtual Bluetooth LE battery

Use this option to test a Core Bluetooth central in a trusted iOS Simulator build. Each app process gets one virtual peripheral. The app uses its ordinary scan, connection and GATT delegate methods. The adapter runs entirely in the app process. It never scans the host radio, requests system Bluetooth permission or advertises to nearby devices.

## Start a session

1. Follow the [client protocol](protocol.md) to inspect the app, reserve a ticket and launch with both `offline: true` and `synthetic_bluetooth: true`. The CLI flags are `--offline --synthetic-bluetooth`. Enable the option for each new process that needs it.
2. In control v2 `hello`, check that both flags and `can_drive` are true, `fidelity.bluetooth` is `simulated`, and `commands` contains `bluetooth` and `set_bluetooth` exactly once each. Both commands require owner or driver access.
3. Start a scan in the app. Select the discovered peripheral, connect and read its Battery Level characteristic. Use `set_bluetooth` to exercise low battery, link loss and recovery. Wait for the app's UI to reflect the callbacks before asserting its behavior.

## Control v2

Each new process starts powered on at 75 percent, with zero discoveries and reads. The following examples show the entire `args` object. Normal instance and generation checks apply.

| Command | Arguments | Behavior |
| --- | --- | --- |
| `bluetooth` | `{}` | Read the current simulation without a ticket. |
| `set_bluetooth` | `{"battery":5}` | Make the next successful read return 5 percent. |
| `set_bluetooth` | `{"state":"powered_off"}` | Stop scans, clear links and invalidate pending GATT operations. |
| `set_bluetooth` | `{"state":"powered_on","battery":100}` | Restore power and set the next battery value together. |

Supply at least one of `state` and `battery`. The only states are `powered_on` and `powered_off`. Battery levels are integers from 0 through 100. Omitted fields retain their values. Reserve one ticket per change and recover a lost response using the same ticket. A fresh receipt such as `{"dispatched":true,"sequence":12}` acknowledges dispatch. The app receives callbacks asynchronously.

An example read after one discovery and two successful Battery Level reads follows.

```json
{"state":"powered_on","battery":5,"scanning":false,"connected":true,"discoveries":1,"reads":2,"sequence":13}
```

`scanning` and `connected` indicate whether any live central manager in this app is scanning or connected. Discovery and read counts accumulate across managers in this process. A battery change sends no unsolicited update. The app must read again. Powering on does not restart scans or restore prior connections.

Rust clients can use `Control::bluetooth()` and `Control::set_bluetooth(ticket, state, battery)`. For example, `control.set_bluetooth(&ticket, Some(BluetoothState::PoweredOff), None)?` leaves the battery level unchanged.

## What the app sees

| Property | Simulated value |
| --- | --- |
| Name | `appsim Battery` |
| Identifier | `0000180F-0000-4000-8000-000000002A19` |
| Advertisement | Connectable, Battery Service `180F`, RSSI −48 dBm |
| GATT | One primary service with one read-only Battery Level characteristic `2A19`, encoded as one unsigned byte |
| Authorization | Allowed within the simulation, with no system prompt |

A matching or unfiltered scan emits one advertisement. A different service filter produces no match. The central keeps scanning until stopped or powered off. The adapter uses the manager's callback queue, defaulting to the main queue. Each central owns its own peer object and connection. Reconnect and rediscover the service and characteristic after a disconnect.

An app-initiated disconnect completes without an error. Power loss delivers a disconnect with `CBErrorPeripheralDisconnected`. A connection attempt while powered off fails with `CBErrorConnectionFailed`. A disconnected read returns `CBErrorNotConnected`. Reading a characteristic retained from a previous connection returns `CBErrorInvalidHandle` after reconnecting. A write with response returns `CBATTErrorWriteNotPermitted`.

## Coverage and limits

This fixture covers the central role with one fixed peripheral. It omits real authorization flows, pairing, duplicate advertisements, custom peripherals, writable characteristics, subscriptions, restoration, automatic reconnection, background execution and radio timing. The peripheral manager reports `unsupported`. Custom manager subclasses are unsupported. The control response contains only simulated state and counters.

## Verify with the guarded sample

The sample verifies the injected constructor implementations before allocating a manager. With the option disabled it shows an inert screen. The integration suite checks the app's own accessibility labels alongside control responses, including filtered and canceled scans, an interrupted connection, battery boundaries, write rejection, power loss, stale characteristics, isolation, access controls and ticket replay. A second central checks delivery on an app-supplied queue while the first remains connected.

```sh
bash fixtures/Bluetooth/build.sh
APPSIM_CLI="$PWD/target/debug/appsim" python3 -B tests/bluetooth.py
```
