#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/build/fixtures/symbol-rows/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string symbol-rows "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.symbol-rows "$out/Info.plist"
plutil -replace CFBundleName -string SymbolRows "$out/Info.plist"
plutil -remove UIApplicationSceneManifest.UISceneConfigurations "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$root/build/symbol-rows-swift-cache" \
    -o "$out/Counter" SymbolRows.swift
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/symbol-rows/Counter.app"
