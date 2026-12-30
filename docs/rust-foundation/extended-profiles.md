# Additional display profiles

Use these synthetic layouts to exercise a narrow phone, a large phone that
changes width class on rotation, and a full-screen tablet. The runtime remains
Mac Catalyst. The [two measured phones](visual.md) retain their existing
settings and `iphone-17-pro` remains the default.

## Layout contract

Dimensions and safe areas are in logical points. Insets follow top, left,
bottom, right order. Each pair of size classes gives width first.

| Profile | Portrait size | Scale | Portrait insets | Landscape insets | Portrait classes | Landscape classes |
| --- | --- | --- | --- | --- | --- | --- |
| `iphone-compact` | 375 × 667 | 2× | 20, 0, 0, 0 | 0, 0, 0, 0 | Compact, regular | Compact, compact |
| `iphone-large` | 440 × 956 | 3× | 62, 0, 34, 0 | 0, 62, 20, 62 | Compact, regular | Regular, compact |
| `ipad-11` | 834 × 1194 | 2× | 24, 0, 20, 0 | 24, 0, 20, 0 | Regular, regular | Regular, regular |

Rotation swaps the window dimensions. Native screen bounds stay in portrait
pixels. A tablet reports 1668 × 2388 native pixels even when a landscape PNG
at 1× measures 1194 × 834. Input always uses the current logical window.
Refresh the geometry revision after rotation before sending more input.
H.264 rounds odd pixel dimensions down to even. A compact phone at 1×
streams 374 × 666 pixels while its PNG retains all 375 × 667 pixels.

The large phone retains a top cutout in portrait. The compact display has
square corners. The tablet has an illustrative 18-point corner radius and
keeps the status region in both orientations. The viewer uses a cutout-free
status bar on the compact display and tablet, with an optional
[instance clock](tools.md#show-the-instance-time). App screenshots and
video exclude all viewer artwork.

## Selecting a profile

Pass the same `profile` to `inspect` and `launch`. Rust clients can use
`Client::inspect_profile` and `LaunchOptions::profile` with
`PhoneProfile::PhoneCompact`, `PhoneProfile::PhoneLarge` or `PhoneProfile::Pad11`.
A relaunch inherits the prior selection unless given a new profile. Each
selection applies to one generation. Confirm it through `status` and `hello`.

The tablet reads `UISupportedInterfaceOrientations-iphoneos~ipad` first,
then `UISupportedInterfaceOrientations~ipad`, then the platform-wide and
shared declarations. The phones follow the same order with `~iphone`.
An absent declaration allows both axes. An explicit list with no supported
axis fails with `unsupported`. A malformed declaration fails with
`invalid_build`. The engine repeats the check on the staged input. Only the
prepared copy receives the selected device family.

Use `geometry.visual` for the observed idiom, size classes, safe area and
status region. The tablet reports `pad` and `fidelity.visual` of
`tablet_traits`. The phones report `phone` and `phone_traits`.
The compact phone reports `iPhone99,1`, the large phone reports `iPhone99,2`
and the tablet reports `iPad99,1`. These synthetic machine identifiers
carry no hardware capability guarantees.

## Reproduce with the sample

From a checkout with the engine and viewer built, run the same Simulator
bundle under different profiles.

```sh
bash fixtures/Counter/build.sh visual-profile
target/release/appsim run build/fixtures/visual-profile/Counter.app \
  --offline --profile ipad-11 --viewer "$PWD/build/viewer/appsim-viewer"
APPSIM_CLI="$PWD/target/release/appsim" python3 -B tests/extended_profiles.py
```

The [checks](../../tests/extended_profiles.py) compare values read inside
the UIKit sample with the live engine reports. They rotate both ways,
reject stale input, toggle a switch, sample the marker in the PNG, and
increase and restore Dynamic Type. They read an H.264 keyframe and decode
it when `ffmpeg` is available. A disposable copy exercises conflicting
family declarations and inheritance across relaunch.

These are layout tests. Pixel equivalence to specific hardware, compatibility
mode for phone-only apps, Stage Manager, split view, floating keyboards and
system chrome are outside their scope. The keyboard uses the shared simulated
layout. Use a paired iOS or iPadOS reference to investigate rendering differences.
