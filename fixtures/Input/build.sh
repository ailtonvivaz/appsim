#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/input/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string input "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.input "$out/Info.plist"
plutil -replace CFBundleName -string Input "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$root/build/input-swift-cache" \
    -o "$out/Counter" Input.swift
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/input/Counter.app"
