#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="../../build/fixtures/checkout/Checkout.app"
mkdir -p "$out"
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string org.appsim.fixture.checkout "$out/Info.plist"
plutil -replace CFBundleName -string Checkout "$out/Info.plist"
plutil -replace CFBundleExecutable -string Checkout "$out/Info.plist"
plutil -replace FixtureMode -string checkout "$out/Info.plist"
plutil -replace UIApplicationSceneManifest.UISceneConfigurations.UIWindowSceneSessionRoleApplication.0.UISceneDelegateClassName -string CheckoutScene "$out/Info.plist"
plutil -insert NSAppTransportSecurity -json '{"NSAllowsLocalNetworking":true}' "$out/Info.plist"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -parse-as-library -warnings-as-errors -module-cache-path "$(cd ../../build && pwd -P)/checkout-swift-cache" \
    -o "$out/Checkout" Checkout.swift
/usr/bin/codesign -f -s - "$out"
echo "build/fixtures/checkout/Checkout.app"
