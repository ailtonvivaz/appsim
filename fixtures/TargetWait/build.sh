#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/target-wait/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string target-wait "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.target-wait "$out/Info.plist"
plutil -replace CFBundleName -string TargetWait "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation \
    -o "$out/Counter" TargetWait.m
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/target-wait/Counter.app"
