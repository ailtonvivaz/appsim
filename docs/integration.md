# Connect a tool to appsim

Use the executable as a child process. A test runner, editor or desktop application can implement the same interface in any language. The adapter owns the connection. The engine owns app processes and their storage. The caller chooses selectors, assertions, retries and the final verdict.

## Start with a read

From a source checkout on Apple silicon, build the command and a small trusted app.

```sh
cargo build --locked --release --bin appsim
bash fixtures/Counter/build.sh swift-uikit
node examples/inspect.mjs target/release/appsim build/fixtures/swift-uikit/Counter.app
```

The [Node.js example](../examples/inspect.mjs) needs no npm packages. It sends one management request, validates the matching response and prints the build digest, architecture and platform. This is an inspection only. The job of checking a live app begins after launch.

## Discover optional tools

[Choose the tools](rust-foundation/tools.md) for each generation before launch. A client can inspect local HTTP requests, check a biometric prompt, change the clock or record supported mixer audio without owning a device. Match each command and its fidelity level to the live handshake. An observer can discover a tool even when its data requires a driver or owner.

## Implement one interaction

Use the [Python example](../examples/counter.py) for the wire format, the [Swift example](../examples/counter.swift) for a native client, or the [Rust example](../examples/counter.rs) with the SDK built using `--no-default-features`. Each uses a separate process for the engine.

| Your tool needs to | What the adapter does |
| --- | --- |
| Identify a build | Invoke `appsim request` with management v1. Send `inspect` with the absolute bundle path. Pin the returned build digest. |
| Create an instance | Obtain an owner credential, reserve a ticket and retain both privately before sending `launch`. Keep the returned instance and generation together. |
| Wait for readiness | Renew the lease every ten seconds, including during preparation. Query `status` until health is `interactive`. Handle terminal states and the startup deadline. |
| Discover live capabilities | Start `appsim control`, send control v2 `hello` first and verify the target, build, protocol and commands. Advertise only the supported subset. |
| Observe a screen | Read `geometry` and `tree`. Track revisions for this generation. A partial tree cannot establish that an element is absent. |
| Act once | Resolve the current target, reserve a new ticket and send `touch` with logical coordinates and the numeric `geometry.revision` from the tree. Verify the new value and the marker in `shot`. |
| Watch while interacting | Open another control process with its own `hello`. After `stream` switches to binary H.264 frames, keep all other commands on the first connection. |
| Finish | Request `stop`, wait for exit and complete cleanup, then `reconcile` until the run is no longer held. Use a disposal grant, its own reservation and `dispose`. Verify the result. |

Every management command gets a new process and a single UTF-8 JSON line on stdin. A control process handles successive requests for one authenticated generation. Read the entire response before sending the next request. Keep credentials out of arguments and logs. Use separate observer and driver grants when different consumers share an instance.

If the connection drops after a change, recover the original ticket with [`operation`](rust-foundation/protocol.md#recover-a-lost-launch-reply). Report uncertainty until you know the outcome. A fresh ticket can repeat the action. An interrupted bridge also leaves the owner responsible for the lease.

The [protocol reference](rust-foundation/protocol.md) defines field limits, deadlines, chunk integrity, error codes and retention. The executable and its private state directory must remain consistent across reconnects. Clients never need to discover a socket, read a database or signal an app by PID.

## Prove that the adapter can fail

After building the example above, run both cases. The first succeeds. The second deliberately exposes a button that accepts a touch without changing the value. Your runner must report the second case as a missing effect.

```sh
python3 examples/counter.py target/release/appsim build/fixtures/swift-uikit/Counter.app
bash fixtures/Counter/build.sh inert
python3 examples/counter.py target/release/appsim build/fixtures/inert/Counter.app
```

For a repeatable check of both outcomes, run the [installed package test](rust-foundation/README.md#package-smoke-test). It also drops launch and tap replies and checks that recovery observes exactly one launch and one tap.
