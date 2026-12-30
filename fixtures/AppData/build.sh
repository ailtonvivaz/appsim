#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/app-data/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.appdata "$out/Info.plist"
# Foundation names its temporary replacement directory after CFBundleName.
# Keep this distinct from the executable to exercise atomic app writes.
plutil -replace CFBundleName -string AppData "$out/Info.plist"
plutil -replace FixtureMode -string app-data "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation -lsqlite3 \
    -o "$out/Counter" AppData.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/app-data/Counter.app"
