#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/location/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.example.fixture.location "$out/Info.plist"
plutil -replace FixtureMode -string location "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -framework CoreLocation \
    -o "$out/Counter" Location.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/location/Counter.app"
