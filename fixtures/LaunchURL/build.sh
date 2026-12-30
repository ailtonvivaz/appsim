#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
build_fixture() {
    local mode="$1"
    local out="$root/build/fixtures/launch-url-$mode/Counter.app"
    local condition
    case "$mode" in
        delegate) condition=DELEGATE ;;
        scene) condition=SCENE ;;
        swiftui) condition=SWIFTUI ;;
        *) echo "Expected delegate, scene or swiftui" >&2; exit 2 ;;
    esac
    mkdir -p "$out"
    cp Info.plist "$out/Info.plist"
    plutil -replace CFBundleIdentifier -string "org.appsim.fixture.launch.$mode" "$out/Info.plist"
    case "$mode" in
        delegate) plutil -remove UIApplicationSceneManifest "$out/Info.plist" ;;
        swiftui) plutil -remove UIApplicationSceneManifest.UISceneConfigurations "$out/Info.plist" ;;
    esac
    xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
        -parse-as-library -D "$condition" -module-cache-path "$root/build/launch-url-swift-cache" \
        -o "$out/Counter" LaunchURL.swift
    /usr/bin/codesign -f -s - "$out"
    echo "build/fixtures/launch-url-$mode/Counter.app"
}

if [[ $# == 0 ]]; then set -- delegate scene swiftui; fi
for mode in "$@"; do build_fixture "$mode"; done
