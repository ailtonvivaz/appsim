#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/camera/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.example.fixture.camera "$out/Info.plist"
plutil -replace CFBundleName -string Camera "$out/Info.plist"
plutil -replace FixtureMode -string camera "$out/Info.plist"
plutil -insert NSCameraUsageDescription -string "Preview a test scene, take a photo or scan a QR code." "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework QuartzCore \
    -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework CoreGraphics \
    -framework ImageIO -o "$out/Counter" Camera.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/camera/Counter.app"
