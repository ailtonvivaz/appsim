#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/sample-libraries/Counter.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.example.fixture.samplelibraries "$out/Info.plist"
plutil -replace FixtureMode -string sample-libraries "$out/Info.plist"
plutil -insert NSContactsUsageDescription -string "Display sample contacts." "$out/Info.plist"
plutil -insert NSCalendarsFullAccessUsageDescription -string "Display sample events." "$out/Info.plist"
plutil -insert NSPhotoLibraryUsageDescription -string "Display sample pictures." "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation \
    -framework CoreGraphics -framework Contacts -framework EventKit -framework Photos \
    -o "$out/Counter" SampleLibraries.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/sample-libraries/Counter.app"
