#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build="$(cd ../.. && pwd -P)/build/fixtures/regional-clock"
out="$build/RegionalClock.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.example.fixture.clock "$out/Info.plist"
plutil -replace CFBundleName -string RegionalClock "$out/Info.plist"
plutil -replace CFBundleExecutable -string RegionalClock "$out/Info.plist"
plutil -replace FixtureMode -string regional-clock "$out/Info.plist"
plutil -replace UIApplicationSceneManifest.UISceneConfigurations.UIWindowSceneSessionRoleApplication.0.UISceneDelegateClassName \
    -string ClockScene "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -c ClockProbe.m -o "$build/ClockProbe.o"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -module-cache-path "$build/simulator-cache" -import-objc-header ClockProbe.h \
    -o "$out/RegionalClock" RegionalClock.swift "$build/ClockProbe.o"
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/regional-clock/RegionalClock.app"
