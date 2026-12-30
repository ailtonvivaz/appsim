#!/bin/bash
# Optional development fixture. Supply prebuilt, matching simulator frameworks.
set -euo pipefail
cd "$(dirname "$0")"
work="$PWD/../../build/react-counter"
out="$PWD/../../build/fixtures/react-native/Counter.app"
cache="${APPSIM_PODS_CACHE:-$HOME/Library/Caches/CocoaPods/Pods}"
resolve_pod() {
    local spec name="$1" version="$2"
    for spec in "$cache/Specs/External/$name"/*.podspec.json; do
        if [[ -f "$spec" && "$(plutil -extract version raw "$spec")" == "$version" ]]; then
            printf '%s/External/%s/%s\n' "$cache" "$name" "$(basename "$spec" .podspec.json)"
            return
        fi
    done
    echo "Missing $name $version in the selected CocoaPods cache" >&2
    return 1
}
react="$(resolve_pod React-Core-prebuilt 0.88.1)"
dependencies="$(resolve_pod ReactNativeDependencies 0.88.1)"
hermes="$(resolve_pod hermes-engine 260318099.0.5)"
slice=ios-arm64_x86_64-simulator
core="$react/React.xcframework/$slice"
deps="$dependencies/framework/packages/react-native/ReactNativeDependencies.xcframework/$slice"
runtime="$hermes/destroot/Library/Frameworks/universal/hermesvm.xcframework/$slice"
mkdir -p "$work/filemap" "$out/Frameworks"
cp index.js babel.config.js bundle.cjs package.json "$work/"
if [[ ! -d "$work/node_modules" ]]; then
    echo "Install the optional development dependencies under build/react-counter first" >&2
    exit 1
fi
cp ../Counter/Info.plist "$out/Info.plist"
plutil -replace FixtureMode -string react-native "$out/Info.plist"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 -fobjc-arc \
    -isystem "$react/Headers" -F "$core" -F "$deps" -F "$runtime" -framework React \
    -framework UIKit -framework Foundation -Wl,-rpath,@executable_path/Frameworks \
    -o "$out/Counter" main.m
for framework in "$core/React.framework" "$deps/ReactNativeDependencies.framework" "$runtime/hermesvm.framework"; do
    name="$(basename "$framework" .framework)"
    dest="$out/Frameworks/$name.framework"
    mkdir -p "$dest"
    cp "$framework/Info.plist" "$dest/"
    xcrun lipo "$framework/$name" -thin arm64 -output "$dest/$name"
    chmod 755 "$dest/$name"
    for resource in "$framework"/*.bundle "$framework"/*.xcprivacy; do
        if [[ -e "$resource" ]]; then cp -R "$resource" "$dest/"; fi
    done
    /usr/bin/codesign -f -s - "$dest"
done
(cd "$work" && node bundle.cjs "$out/counter.jsbundle")
if [[ -f "$out/counter.jsbundle.js" ]]; then mv "$out/counter.jsbundle.js" "$out/counter.jsbundle"; fi
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/react-native/Counter.app"
