#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/display-access/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string display-access "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.display-access "$out/Info.plist"
plutil -replace CFBundleName -string DisplayAccess "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$root/build/display-access-swift-cache" \
    -o "$out/Counter" DisplayAccess.swift
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/display-access/Counter.app"
