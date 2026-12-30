#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

if ! xcrun --sdk macosx --find swiftc >/dev/null 2>&1 ||
   ! xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1; then
  echo "Viewer tests require the Swift compiler and macOS SDK." >&2
  exit 77
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/appsim-viewer-checks.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
sources=()
for source in viewer/*.swift; do
  [[ "$source" == viewer/main.swift ]] || sources+=("$source")
done
entry=tests/viewer_checks/ExportTests.swift
if [[ $# -gt 0 ]]; then
  [[ $# == 2 && $2 == /* ]] || exit 2
  case "$1" in
    --build-live) entry=tests/viewer_checks/LiveExport.swift ;;
    --build-input) entry=tests/viewer_checks/LiveInput.swift ;;
    --build-device) entry=tests/viewer_checks/LiveDevice.swift ;;
    *) exit 2 ;;
  esac
fi
xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
  -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$scratch/modules" \
  -framework AppKit -framework AVFoundation -framework VideoToolbox \
  "${sources[@]}" "$entry" -o "$scratch/viewer-tests"

# Compile before the Python fixture starts its lease. Never overwrite a
# caller's existing directory or accept the live grant on the command line.
if [[ $# == 2 ]]; then
  mkdir -m 700 "$2"
  mv "$scratch/viewer-tests" "$2/viewer-tests"
  exit 0
fi

# A restrictive inherited umask must not mask an overly permissive file mode.
umask 022
cd "$scratch"
./viewer-tests
