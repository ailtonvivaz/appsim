# Releasing appsim

The first preview, v0.1.0, is source only. The first signed release will add an Apple silicon disk image and the Homebrew cask. Tags are immutable. Never reuse a version.

## Prepare the GitHub environments

Restrict both environments to version tags matching `v*`. Restrict creation of those tags to maintainers. Use the repository's Actions settings to store secrets. Never commit signing files or put a secret in workflow inputs or logs.

| Environment | Secret | Value |
| --- | --- | --- |
| mac-signing | APPLE_CERTIFICATE | Base64 of a password-protected Developer ID Application PKCS#12 export |
| mac-signing | APPLE_CERTIFICATE_PASSWORD | Password of that export |
| mac-signing | APPLE_SIGNING_IDENTITY | Full Developer ID Application identity, including the team ID |
| mac-signing | APPLE_API_KEY | Base64 of the App Store Connect API private key for notarization |
| mac-signing | APPLE_API_KEY_ID | API key ID |
| mac-signing | APPLE_API_ISSUER | API issuer ID |
| homebrew | HOMEBREW_TAP_DEPLOY_KEY | Dedicated SSH deploy key with write access to the tap only |

A temporary keychain password is generated for each signing job. Only the signing step receives the Apple keys. Only the tap update step receives the SSH key. Pull requests run without release credentials.

## Cut a version

1. Update the version in Cargo.toml and Cargo.lock together. Merge the reviewed change into main. Confirm Checks, Security, Installed package and Documentation passed on that commit.
2. Tag that commit with the matching `vX.Y.Z` and push only the tag. Release checks the version and main ancestry, repeats the audit and tests, then builds a fresh package on an Apple silicon runner.
3. The signing job checks both executables, updates the inventory after signing, signs and notarizes the DMG, staples the ticket and runs both clients against the mounted image. It then archives the same signed folder as `appsim-X.Y.Z-macos-arm64.tar.gz` and checks that its contents match the image. An error stops publication. No unsigned fallback is published.
4. Review the draft, test its downloads, confirm the checksums and edit the release notes. Select **Publish release** in GitHub when ready. Keep it as the latest full release for Homebrew. This step publishes the tested bytes without rebuilding them.
5. Homebrew downloads the published disk image, verifies it against SHA256SUMS and changes only the appsim cask in the tap. Once the workflow succeeds, install with `brew install --cask ailtonvivaz/tap/appsim` and run `appsim --version`. To retry a failed tap update, run Homebrew on the same release tag.

The source ZIP includes the repository contents at the tag. The disk image contains an appsim folder with the CLI and viewer next to each other in bin, the inventory, license notices and examples. Keep the folder together. The tar.gz holds the same files in a folder named after the version, for tools that download and unpack appsim without mounting an image.

## Verify changes

On a Mac, run the [contributor checks](CONTRIBUTING.md), then `bash scripts/check.sh regression`. The regression suite needs a release CLI or APPSIM_CLI. It exercises video pacing, drawing, Home, camera and app data. The latency check uses 5 warmup rounds and 30 measurements per operation. The artifact records median and p95 in milliseconds. The initial median budgets are 15 ms for geometry, 30 ms for the accessibility tree and 100 ms for a PNG. These thresholds apply only to this sample.

Documentation validates the static site on every pull request. Only main can deploy the checked output to Pages. Security scans the repository history and working tree, checks the Rust lockfile and reviews dependencies introduced by pull requests.
