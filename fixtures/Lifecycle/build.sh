#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-native}" in
    native)
        out="../../build/fixtures/lifecycle/Lifecycle.app"
        mkdir -p "$out"
        cp ../Counter/Info.plist "$out/Info.plist"
        plutil -replace CFBundleIdentifier -string org.example.fixture.lifecycle "$out/Info.plist"
        plutil -replace CFBundleName -string Lifecycle "$out/Info.plist"
        plutil -replace CFBundleExecutable -string Lifecycle "$out/Info.plist"
        plutil -replace FixtureMode -string lifecycle "$out/Info.plist"
        plutil -replace UIApplicationSceneManifest.UISceneConfigurations.UIWindowSceneSessionRoleApplication.0.UISceneDelegateClassName \
            -string LifecycleScene "$out/Info.plist"
        xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
            -parse-as-library -module-cache-path ../../build/lifecycle-swift-cache \
            -o "$out/Lifecycle" Lifecycle.swift
        ;;
    react-native)
        # Reuse the optional prebuilt runtime without modifying its sources,
        # dependencies, app or bundle. Metro runs locally in production mode.
        runtime="$PWD/../../build/fixtures/react-native/Counter.app"
        work="$PWD/../../build/react-counter"
        if [[ ! -d "$work/node_modules" || ! -f "$runtime/Counter" ]]; then
            echo "Build the optional React Native counter fixture first" >&2
            exit 1
        fi
        out="$PWD/../../build/fixtures/lifecycle-react-native/Counter.app"
        mkdir -p "$out"
        cp -R "$runtime/." "$out/"
        plutil -replace CFBundleIdentifier -string org.example.fixture.lifecycle.react "$out/Info.plist"
        script="$PWD/bundle.cjs"
        (cd "$work" && node "$script" "$out/counter.jsbundle")
        if [[ -f "$out/counter.jsbundle.js" ]]; then mv "$out/counter.jsbundle.js" "$out/counter.jsbundle"; fi
        ;;
    *) echo "Expected native or react-native" >&2; exit 2 ;;
esac
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "$out"
