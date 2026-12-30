#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/accessibility/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string accessibility "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.accessibility "$out/Info.plist"
plutil -replace CFBundleName -string Accessibility "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework CoreGraphics -framework Foundation \
    -o "$out/Counter" Accessibility.m
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/accessibility/Counter.app"
