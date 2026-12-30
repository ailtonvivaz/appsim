#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/motion/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string motion "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.motion "$out/Info.plist"
plutil -replace CFBundleName -string Motion "$out/Info.plist"
plutil -insert NSMotionUsageDescription -string "Display the test motion samples." "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework CoreMotion \
    -o "$out/Counter" main.m
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/motion/Counter.app"
