#!/bin/bash
# Optional sibling of the counter. Reuse its signed runtime and local packages.
set -euo pipefail
cd "$(dirname "$0")"
case "$#:${1:-}" in
    0:) mode=react-form; identifier=org.appsim.fixture.reactform; accessory=false ;;
    1:accessory) mode=react-form-accessory; identifier=org.appsim.fixture.reactform.accessory; accessory=true ;;
    *) echo "Usage: bash build-form.sh [accessory]" >&2; exit 2 ;;
esac
build="$PWD/../../build"
runtime="$build/fixtures/react-native/Counter.app"
packages="$build/react-counter"
work="$build/$mode"
out="$build/fixtures/$mode/Counter.app"
if [[ ! -f "$runtime/Counter" || ! -d "$packages/node_modules" ]]; then
    echo "Build the optional React Native counter fixture first" >&2
    exit 1
fi

# The offline lifecycle bundler resolves packages from its working directory
# and the entry point next to the script. Keep the original entry point intact.
mkdir -p "$work/generated"
cp ../Lifecycle/bundle.cjs "$work/"
cp form.js "$work/index.js"
printf '{"accessory":%s}\n' "$accessory" > "$work/form-options.json"
(cd "$packages" && node "$work/bundle.cjs" "$work/generated/form.js")

mkdir -p "$out"
cp -R "$runtime/." "$out/"
cp "$work/generated/form.js" "$out/counter.jsbundle"
plutil -replace CFBundleIdentifier -string "$identifier" "$out/Info.plist"
plutil -replace CFBundleName -string ReactForm "$out/Info.plist"
plutil -replace FixtureMode -string "$mode" "$out/Info.plist"
/usr/bin/codesign -f -s - "$out"
/usr/bin/codesign --verify --deep --strict "$out"
echo "build/fixtures/$mode/Counter.app"
