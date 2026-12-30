#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/prompt/Prompt.app"
mkdir -p "$out"
cp Info.plist "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
    -fobjc-arc -Wall -Werror -framework UIKit -framework Foundation \
    -framework AVFoundation -framework Contacts -framework Photos -framework EventKit \
    -framework UserNotifications -framework CoreLocation -framework AppTrackingTransparency \
    -framework Speech -framework CoreMotion -o "$out/Prompt" main.m
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/prompt/Prompt.app"
