#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/simulation/Simulation.app"
mkdir -p "$out"
cp Info.plist "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation \
    -framework AVFoundation -framework CoreLocation -o "$out/Simulation" main.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/simulation/Simulation.app"
