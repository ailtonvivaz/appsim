#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/accessibility-status/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string accessibility-status "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.accessibility-status "$out/Info.plist"
plutil -replace CFBundleName -string AccessibilityStatus "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework CoreGraphics \
    -o "$out/Counter" main.m
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/accessibility-status/Counter.app"
