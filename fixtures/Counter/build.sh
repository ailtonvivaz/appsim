#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mode="${1:-swift-uikit}"
flags=(-fobjc-arc -Wall -Werror)
source_file=main.m
case "$mode" in
    normal|inert|animated|drawing|delayed|stall-on-start|no-surface|exit-on-start|signal-on-start|exit-on-tap|ignore-stop|swift-uikit|swiftui|visual-profile|probe) ;;
    keychain) source_file=keychain.m ;;
    tabs|labels) source_file="$mode.m"; flags+=(-framework CoreGraphics) ;;
    redaction) flags+=(-DFIXTURE_REDACTION) ;;
    *) echo "Unknown fixture mode" >&2; exit 2 ;;
esac
out="../../build/fixtures/$mode/Counter.app"
mkdir -p "$out"
cp Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string "$mode" "$out/Info.plist"
if [[ $mode == labels ]]; then
    plutil -replace CFBundleIdentifier -string org.appsim.fixture.labels "$out/Info.plist"
fi
case "$mode" in
    swift-uikit|swiftui|visual-profile)
        xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
            -parse-as-library -D "$(echo "$mode" | tr 'a-z-' 'A-Z_')" \
            -module-cache-path ../../build/swift-cache -o "$out/Counter" SwiftScene.swift
        ;;
    *)
        xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
            "${flags[@]}" -framework UIKit -framework Foundation -framework Security -framework AVFoundation -framework QuartzCore \
            -o "$out/Counter" "$source_file"
        ;;
esac
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/$mode/Counter.app"
