#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/scroll-input/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string scroll-input "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.scroll-input "$out/Info.plist"
plutil -replace CFBundleName -string ScrollInput "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework CoreGraphics \
    -o "$out/Counter" ScrollInput.m
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/scroll-input/Counter.app"
