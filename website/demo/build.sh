#!/bin/bash
# Build the sample as an arm64 iOS Simulator app with no network service.
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/site-demo"
bundle="$out/Hike.app"
mkdir -p "$bundle"
cp Info.plist "$bundle/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -warnings-as-errors -module-cache-path "$out/modules" \
    -o "$bundle/Hike" Hike.swift Landscape.swift
/usr/bin/codesign -f -s - "$bundle"
