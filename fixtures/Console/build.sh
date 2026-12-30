#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/console/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.console "$out/Info.plist"
plutil -replace CFBundleName -string Console "$out/Info.plist"
plutil -replace FixtureMode -string console "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation \
    -o "$out/Counter" Console.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/console/Counter.app"
