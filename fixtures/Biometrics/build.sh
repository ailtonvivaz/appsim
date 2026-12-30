#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/biometrics/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.example.fixture.biometrics "$out/Info.plist"
plutil -replace FixtureMode -string biometrics "$out/Info.plist"
plutil -insert NSFaceIDUsageDescription -string "Test a simulated app prompt." "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework LocalAuthentication \
    -o "$out/Counter" Biometrics.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/biometrics/Counter.app"
