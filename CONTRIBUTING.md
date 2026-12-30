# Contributing to appsim

A small example that makes a problem repeatable is a useful contribution on its own. Start with an existing [fixture](docs/rust-foundation/README.md#why-several-small-apps) or a public app you can build from source. Report security issues [privately](SECURITY.md).

## Reproduce a difference

1. Record your appsim revision, macOS, Xcode, build mode and profile. Start from disposable state.
2. Describe the first action whose **visible result** differs. Include a control case that would catch a false success.
3. For rendering changes, use the same simulator build, coordinates, scale, appearance, language and text size. Compare the original app pixels. Keep the viewer frame out of the comparison. See [capture guidance](docs/rust-foundation/visual.md#comparing-against-ios).
4. Share only minimal, synthetic data. Omit proprietary bundles, personal paths, credentials, raw session logs and unrelated captures.

## Change the engine

Keep process ownership in the Rust engine, Apple framework adaptations in the native layer and scenario decisions in the client. Fix the behavior of a control or framework across apps. Avoid matching a particular screen, bundle identifier or label. Add a focused check that would have failed before the change.

Changes to a command need an update to the [protocol](docs/rust-foundation/protocol.md), a case for unsupported capabilities and a check from an independent client. Treat an uncertain result as unresolved until a receipt or an observation establishes what happened.

## Check a trusted checkout

Use an Apple silicon Mac with Xcode, Rust and Python 3. The native check also uses Node.js. The smoke test needs the Rust standard library notices installed with the toolchain.

```sh
bash scripts/check.sh quick
bash scripts/check.sh native
cargo fetch --locked --target aarch64-apple-darwin
bash scripts/check.sh smoke
```

For [optional tools](docs/rust-foundation/tools.md), run `bash scripts/check.sh tools` on a trusted Apple silicon Mac. The separate [Metro test](docs/rust-foundation/metro.md) requires a local React Native development setup.

The first two commands are the pull request checks. The last command builds three native counters and a deliberately ineffective control, installs a temporary copy of the package and checks the Rust and Python clients. The installed test is also available as a manual workflow. See [local verification](docs/rust-foundation/README.md#local-verification) for focused checks and optional fixtures.

See the [release guide](RELEASING.md) for signing and distribution.

Open a focused pull request. Include commands, the result before and after your change and anything you could not verify. Keep generated builds and private test artifacts out of the diff. Contributions are licensed under [Apache 2.0](LICENSE).
