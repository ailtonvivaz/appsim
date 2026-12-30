#!/bin/bash
# Local checks used by CI. Run these only on a trusted checkout.
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-quick}" in
    quick)
        cargo fmt --all -- --check
        cargo test --locked --no-default-features --lib --test reader
        cargo check --locked --no-default-features --examples
        python3 -B tests/package_layout.py
        python3 -B tests/release_pipeline.py
        ;;
    native)
        cargo test --locked
        bash fixtures/Counter/build.sh swift-uikit
        cargo build --locked --release --bin appsim
        bash viewer/build.sh
        node examples/inspect.mjs target/release/appsim build/fixtures/swift-uikit/Counter.app
        ;;
    regression)
        for mode in normal animated drawing; do
            bash fixtures/Counter/build.sh "$mode"
        done
        for fixture in Input Camera AppData; do
            bash "fixtures/$fixture/build.sh"
        done
        export APPSIM_CLI="${APPSIM_CLI:-$PWD/target/release/appsim}"
        (cd tests && python3 -B -m unittest -v stream_rate app_rate home camera_extended camera app_data)
        python3 -B tests/latency.py
        ;;
    tools)
        cargo build --locked --release --bin appsim
        cargo build --locked --release --no-default-features --example reader
        for mode in normal ignore-stop visual-profile; do
            bash fixtures/Counter/build.sh "$mode"
        done
        for fixture in Announcements AppData AudioOutput Biometrics Bluetooth Diagnostics \
                       Motion NetworkFlows RegionalClock SampleLibraries UserNotifications; do
            bash "fixtures/$fixture/build.sh"
        done
        export APPSIM_CLI="$PWD/target/release/appsim"
        export APPSIM_READER="$PWD/target/release/examples/reader"
        cargo test --locked --no-default-features --test sdk_features tools:: -- --ignored --test-threads=1
        for suite in first_release_tools app_data audio_output biometrics bluetooth diagnostics \
                     extended_profiles motion network_flows reader regional_clock \
                     sample_libraries status_clock user_notifications; do
            python3 -B "tests/$suite.py" -v
        done
        ;;
    smoke)
        for mode in swift-uikit swiftui normal inert; do
            bash fixtures/Counter/build.sh "$mode"
        done
        cargo build --locked --release --no-default-features --example counter
        package="$(python3 -B scripts/package.py)"
        if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
            echo "package=$package" >> "$GITHUB_OUTPUT"
        fi
        python3 -B tests/packaged.py "$package" --native-only
        ;;
    *)
        echo 'Usage: bash scripts/check.sh [quick|native|tools|smoke|regression]' >&2
        exit 2
        ;;
esac
