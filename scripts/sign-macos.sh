#!/bin/bash
# Only the protected mac-signing job receives signing credentials.
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${GITHUB_REF_TYPE:-} == tag ]] || exit 2
version=$(python3 -B scripts/release.py version "$GITHUB_REF_NAME")
for name in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY APPLE_API_KEY APPLE_API_KEY_ID APPLE_API_ISSUER; do
    if [[ -z "${!name:-}" ]]; then echo "::error::Missing $name"; exit 1; fi
done
[[ $APPLE_SIGNING_IDENTITY == 'Developer ID Application: '* ]] || exit 2
stage=$(mktemp -d "$RUNNER_TEMP/appsim-sign.XXXXXXXX")
chain="$stage/signing.keychain-db"
cleanup() {
    security delete-keychain "$chain" >/dev/null 2>&1 || true
    rm -rf -- "$stage"
}
trap cleanup EXIT
password=$(openssl rand -hex 32)
printf '%s' "$APPLE_CERTIFICATE" | base64 --decode > "$stage/developer.p12"
printf '%s' "$APPLE_API_KEY" | base64 --decode > "$stage/notary.p8"
unset APPLE_CERTIFICATE APPLE_API_KEY
security create-keychain -p "$password" "$chain"
security set-keychain-settings -lut 1800 "$chain"
security unlock-keychain -p "$password" "$chain"
security import "$stage/developer.p12" -k "$chain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
unset APPLE_CERTIFICATE_PASSWORD
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$chain" >/dev/null
security find-identity -v -p codesigning "$chain" | grep -F -- "$APPLE_SIGNING_IDENTITY" >/dev/null
mkdir -m 755 "$stage/image"
ditto "$1" "$stage/image/appsim"
package="$stage/image/appsim"
sign() {
    codesign --force --timestamp --keychain "$chain" --sign "$APPLE_SIGNING_IDENTITY" "$@"
}
for binary in appsim appsim-viewer; do
    sign --options runtime "$package/bin/$binary"
done
python3 -B scripts/release.py refresh "$GITHUB_REF_NAME" "$package"
umask 022
mkdir -p dist
dmg="dist/appsim-$version-arm64.dmg"
hdiutil create -quiet -volname appsim -srcfolder "$stage/image" -format UDZO "$dmg"
sign "$dmg"
xcrun notarytool submit "$dmg" --key "$stage/notary.p8" --key-id "$APPLE_API_KEY_ID" \
    --issuer "$APPLE_API_ISSUER" --wait --timeout 25m
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
codesign --verify --strict "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
# The notarization ticket covers these same signed executables. A tar.gz cannot be stapled.
python3 -B scripts/release.py archive "$GITHUB_REF_NAME" "$package" dist
