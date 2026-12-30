#!/bin/bash
# Reuse the arm64 development frameworks staged by the optional ReactCounter build.
set -euo pipefail
cd "$(dirname "$0")"
base="$PWD/../../build/fixtures/react-native/Counter.app"
out="$PWD/../../build/fixtures/metro/Counter.app"
if [[ ! -d "$base/Frameworks/React.framework" ]]; then
    echo "Build fixtures/ReactCounter first" >&2
    exit 1
fi
mkdir -p "$out"
cp -R "$base/Frameworks" "$out/"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string metro "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.metro "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 -fobjc-arc \
    -DDEBUG=1 -F "$out/Frameworks" -framework React -framework UIKit -framework Foundation \
    -Wl,-rpath,@executable_path/Frameworks -o "$out/Counter" main.m
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/metro/Counter.app"
