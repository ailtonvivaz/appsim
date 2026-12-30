#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/keyboard/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string keyboard "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.keyboard "$out/Info.plist"
plutil -replace CFBundleName -string Keyboard "$out/Info.plist"
plutil -remove UIApplicationSceneManifest.UISceneConfigurations "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$root/build/keyboard-swift-cache" \
    -o "$out/Counter" Keyboard.swift
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/keyboard/Counter.app"
