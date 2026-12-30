#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/audio-output/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string audio-output "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.audio-output "$out/Info.plist"
plutil -replace CFBundleName -string AudioOutput "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -Wno-deprecated-declarations \
    -framework UIKit -framework Foundation -framework CoreGraphics \
    -framework AVFAudio -o "$out/Counter" main.m
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/audio-output/Counter.app"
