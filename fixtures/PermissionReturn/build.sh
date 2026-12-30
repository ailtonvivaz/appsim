#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/permission-return/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.example.fixture.permissionreturn "$out/Info.plist"
plutil -replace FixtureMode -string permission-return "$out/Info.plist"
plutil -insert NSLocationWhenInUseUsageDescription -string "Test foreground authorization." "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework CoreLocation \
    -o "$out/Counter" PermissionReturn.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/permission-return/Counter.app"
