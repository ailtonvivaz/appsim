#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/status-bar/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string status-bar "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.status-bar "$out/Info.plist"
plutil -replace CFBundleName -string StatusBar "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$root/build/status-bar-swift-cache" \
    -o "$out/Counter" StatusBar.swift
fixed="$root/build/fixtures/status-bar-plist/Counter.app"
mkdir -p "$fixed"
cp "$out/Counter" "$fixed/Counter"
cp "$out/Info.plist" "$fixed/Info.plist"
plutil -replace FixtureMode -string status-bar-plist "$fixed/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.status-bar-plist "$fixed/Info.plist"
plutil -insert UIViewControllerBasedStatusBarAppearance -bool NO "$fixed/Info.plist"
plutil -insert UIStatusBarStyle -string UIStatusBarStyleLightContent "$fixed/Info.plist"
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign -f -s - "$fixed"
echo "build/fixtures/status-bar/Counter.app"
echo "build/fixtures/status-bar-plist/Counter.app"
