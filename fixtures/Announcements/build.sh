#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/announcements/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string announcements "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.announcements "$out/Info.plist"
plutil -replace CFBundleName -string Announcements "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$root/build/announcements-swift-cache" \
    -o "$out/Counter" Announcements.swift
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/announcements/Counter.app"
