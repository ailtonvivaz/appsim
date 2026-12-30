#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/value-controls/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string value-controls "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.value-controls "$out/Info.plist"
plutil -replace CFBundleName -string ValueControls "$out/Info.plist"
plutil -replace MinimumOSVersion -string 26.0 "$out/Info.plist"
plutil -remove UIApplicationSceneManifest.UISceneConfigurations "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios26.0-simulator \
    -parse-as-library -module-cache-path "$root/build/value-controls-swift-cache" \
    -o "$out/Counter" ValueControls.swift
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/value-controls/Counter.app"
