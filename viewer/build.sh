#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/build/viewer"
mkdir -p "$out"
scratch="$(mktemp -d "$out/build.XXXXXXXX")"
trap 'rm -f "$scratch/appsim-viewer"; rmdir "$scratch"' EXIT
xcrun --sdk macosx swiftc -O -swift-version 5 -warnings-as-errors \
  -target arm64-apple-macosx14.0 -module-cache-path "$out/modules" \
  -file-prefix-map "$PWD=appsim" -file-prefix-map "$HOME=home" \
  -debug-prefix-map "$PWD=appsim" -debug-prefix-map "$HOME=home" \
  -framework AppKit -framework AVFoundation -framework VideoToolbox \
  viewer/*.swift -o "$scratch/appsim-viewer"
if LC_ALL=C grep -aFq "$HOME/" "$scratch/appsim-viewer"; then
  echo "Viewer contains a local home path" >&2
  exit 1
fi
/usr/bin/codesign --force --sign - "$scratch/appsim-viewer"
"$scratch/appsim-viewer" --self-test >&2
mv -f "$scratch/appsim-viewer" "$out/appsim-viewer"
echo "$out/appsim-viewer"
