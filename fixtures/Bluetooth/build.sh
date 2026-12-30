#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/bluetooth/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.example.fixture.bluetooth "$out/Info.plist"
plutil -replace FixtureMode -string bluetooth "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework CoreBluetooth \
    -o "$out/Counter" Bluetooth.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/bluetooth/Counter.app"
