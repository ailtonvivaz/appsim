#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/heartbeat/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string heartbeat "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.heartbeat "$out/Info.plist"
plutil -replace CFBundleName -string Heartbeat "$out/Info.plist"
plutil -remove UIApplicationSceneManifest.UISceneConfigurations "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$root/build/heartbeat-swift-cache" \
    -o "$out/Counter" Heartbeat.swift
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/heartbeat/Counter.app"
