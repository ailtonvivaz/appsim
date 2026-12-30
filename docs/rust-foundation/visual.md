# Phone appearance and capture

The runtime uses Mac Catalyst. The phone profile controls layout and the values
an app reads while it builds that layout. A matching viewport is only one part
of visual fidelity. An exact rendering claim needs a paired iOS reference for
the same screen, state and runtime version.

This page covers the two measured phones. The [additional display profiles](extended-profiles.md)
cover synthetic compact and large phones and a regular-width tablet.

## Measured phone profiles

| Measurement | Portrait | Landscape |
| --- | --- | --- |
| Default `iphone-17-pro` window in points | 402 × 874 | 874 × 402 |
| Default safe area in points, top / left / bottom / right | 62 / 0 / 34 / 0 | 0 / 62 / 20 / 62 |
| Default capture in pixels at 3× | 1206 × 2622 | 2622 × 1206 |
| `iphone-15-pro` window in points | 393 × 852 | 852 × 393 |
| Smaller safe area in points, top / left / bottom / right | 59 / 0 / 34 / 0 | 0 / 59 / 20 / 59 |
| Smaller capture in pixels at 3× | 1179 × 2556 | 2556 × 1179 |
| Horizontal and vertical size classes | Compact, regular | Compact, compact |
| Display scale | 3× | 3× |

Window measurements on iOS 27.3 covered portrait, landscape and a return
to portrait. UIKit can add insets for a navigation bar, tab bar, sheet or
other container. Measure the window and the content view separately. Native
screen bounds stay in portrait coordinates on rotation.

Both profiles advertise a P3 display gamut to the scene and window. The
capture pipeline still exports sRGB PNGs. The screen and the viewer use
a 62-point display radius on the larger profile and 55 on the smaller one.
The physical display's top cutout extends 152 and 144 pixels into the two
screens respectively. UIKit also exposes symmetric periphery insets along
the corresponding axis in interface coordinates.

## Tab bars and content

In portrait, a full-width floating bar needs a 21-point lower margin and
a 62-point platter. The window still has a 34-point bottom inset. The
[phone adapter](../../native/phone_profile.m) scopes the smaller margin to
the floating provider while UIKit measures and lays out the bar. The
resulting bar, intrinsic height and selected child's bottom inset all
measure 83 points. This avoids moving the buttons inside an oversized bar,
which used to keep the last row 13 points too high at the end of a scroll.

In landscape the bar measures 64 points including a 20-point lower margin.
The adapter leaves transformed bars, other container widths and unknown
provider interfaces to UIKit. After rotation the window gets one more
safe area update once the new size arrives, provided the tabs are visible.
A later rotation cancels a pending update. A controller that has never
loaded its view is left alone.

The [tab fixture](../../fixtures/Counter/tabs.m) measures the actual bar,
its intersection with the window, the buttons, icons, titles and selected child.
The [rotation checks](../../tests/tab_layout.py) verify both profiles before
the first tap, after selection and when several rotations arrive in a row.
For the fixture's three titles the checks cover the horizontal edges at 3×,
heights of 54 points in portrait and 36 in landscape, and the hit regions
at the center and edges. Icon bounds and both weights of each title are
compared to the phone measurements relative to the containing button.
A match against an iOS rendering needs a separate reference pair.

## Presentations and interaction

The engine keeps alerts, sheets, context menus and compact date pickers
in the captured phone scene where UIKit supports the required adapters.
The phone action sheet uses the bottom edge, preserves the cancel row and
uses the simulated keyboard's visibility. The presentation fixture supplies
a popover anchor as a tablet-compatible app might. This must still produce
a phone sheet. The desktop backing window keeps its offscreen origin across
frame changes, including those that occur during dismissal. The viewer
continues to display the app's own scene.

Sharing uses an in-app panel and the instance's clipboard. Built-in actions
follow the requested English or Brazilian Portuguese language. Saving writes
a new file in the instance's private Files directory. Repeating the operation
keeps the previous file. For unnamed image data the panel recognizes a
single PNG or JPEG up to 32 MiB and 64 million pixels. It requests a thumbnail
up to 192 pixels across and retains the supplied bytes for copy and save.
Other unnamed bytes keep the generic document representation. A recognized
image header and readable metadata do not certify the entire payload.

The presentation checks locate actions, verify that each region contains
painted controls on the app's dark background and then touch those controls.
They check the resulting app callbacks and reopen each surface. These checks
cover positioning and reachability. Color thresholds distinguish the panel
from this fixture's background and cannot establish matching iOS materials.

With continuous input, a drag changes app state before release. A client
may observe the tree and capture frames during the contact. The viewer maps
the pointer through the same viewport used for the video. It coalesces moves
under load and cancels a drag when the cursor leaves the phone.

### Interactive sheets

A phone page or form sheet can open at its final position and fade on the desktop runtime. For a default vertical transition with that system animator, the phone adapter moves the presented view from the bottom of its actual container. UIKit still controls the sheet, detents, mask, gesture progress and cancellation. The adapter leaves custom animators, explicit fades, Reduce Motion and the cross-fade preference with UIKit. It also keeps the system behavior when the required class, method signature or view arrangement is unavailable.

During an interactive fade, UIKit can set the target opacity of a sheet to zero while its painted layer remains visible. An existing single contact may continue only on that same sheet during its active dismissal pan. A new hit still requires a visible surface.

The [transition fixture](../../fixtures/Transitions/main.m) paints a strip in the presented page. [The contact checks](../../tests/transitions.py) sample its position during a drag, compare its restored position to the original after cancellation, then dismiss and reopen the sheet. The tests exercise medium and large detents, a custom height selected during appearance, a navigation edge gesture and reduced motion. A mounted sheet keeps the position UIKit assigns when the presentation completes. They measure local behavior. Animation curves, velocity, materials and spacing still require matched iOS captures.

### Display accessibility

In the viewer, choose **Device → Display Accessibility**. Reduce Motion, Reduce Transparency, Bold Text and Increase Contrast each have three modes. **System** removes the override. **On** and **Off** apply until reset or relaunch. No host preference is written. A view can choose its own font, colors and animation policy, so reading a setting alone cannot establish its visible effect.

The [display fixture](../../fixtures/DisplayAccess/DisplayAccess.swift) places a UIKit panel beside a mounted SwiftUI view in landscape and stacks them in portrait. The panels independently convert four flags into 16 possible colors. [Tests](../../tests/display_access.py) read the labels and sample each rendered marker. They check notifications, foreground traits, rotation, concurrent instances, replay after reconnection and relaunch. The SwiftUI view receives no app-side environment injection.

### Accessibility signals

Choose **Device → Accessibility Signals** to change the status an app reads for VoiceOver, Switch Control, AssistiveTouch, Speak Screen, Speak Selection, Guided Access, Invert Colors or Grayscale. An observer can inspect the current state. A driver can choose **System**, **On** or **Off** while the app runs. The app itself decides how to render and expose its controls.

The [UIKit fixture](../../fixtures/AccessibilityStatus/main.m) shows the current value and a color marker for each signal. It also counts effective changes observed in notifications. A button appears while the VoiceOver signal is active. The [checks](../../tests/accessibility_status.py) inspect the button, tap its old coordinates after it disappears, sample the markers after rotation and compare two simultaneous instances. No service runs on behalf of the app. Captures retain the app's pixels, including any color changes the app draws itself.

### Adjustable controls

Option-click a slider, wheel or adjustable counter to inspect its role. With drive permission the viewer offers **−** and **+** for eight seconds when the target is eligible. These buttons appear in the viewer toolbar and stay outside the captured app surface. The viewer checks the same point again before requesting an adjustment. Each action consumes the selection. Inspect the result before adjusting again.

The [native fixture](../../tests/adjustable.py) separates touch counts from accessibility callbacks. It includes an element without an identifier and a disabled sibling. The [viewer checks](../../tests/viewer_inspection.py) exercise both buttons and read-only inspection on an offscreen view. The [SwiftUI checks](../../tests/value_controls.py) compare a slider with its numeric readout, a wheel with its segmented selection and a date column with the bound instant.

### SwiftUI controls at launch

A SwiftUI `Stepper` could terminate the process on the development host, even when it was the only view. It also failed on a form opened well after launch. The [phone adapter](../../native/phone_fidelity.m) lets the hosting controller resolve its first set of control styles with a temporary pad trait. On the next main-queue turn it removes its override and the controller inherits the phone idiom. The window, scene and simulated device retain their phone traits. An app reading the hosting controller's traits during that first pass can observe the temporary value.

On the tested Catalyst runtime, changing the idiom after SwiftUI sets a slider's initial value can reset its thumb to the minimum. Accessibility can still report the intended value. During that first pass, standard sliders attached to SwiftUI containers keep phone traits until the hosting controller has released its pad override. The adapter skips subclasses and controls with an explicit idiom, keeps weak references and leaves the binding and control events to the app. A [form fixture](../../fixtures/InitialControls/InitialControls.swift) exercises continuous, stepped and zero values alongside a stepper. The [capture check](../../tests/visual_profile.py) samples the rendered track before interaction and after the app changes both bindings.

The adapter limits this step to normal windows whose scene delegate or root controller belongs to SwiftUI. It skips controllers with an explicit idiom. Before the first layout it sizes a full-scene window to the selected viewport. Without this step, the tab buttons could keep the initial desktop coordinates even though the rest of the screen already reported the phone dimensions.

The [form fixture](../../fixtures/ValueControls/ValueControls.swift) starts with tabs visible. Its [interaction checks](../../tests/value_controls.py) use the real increment and decrement buttons at both limits, leave and revisit the form, and compare a segmented control with a wheel bound to the same value. They also verify a calendar change against the time wheel and check a secure field by its length. The separate UIKit [tab measurements](../../tests/tab_layout.py) exercise both phone sizes.

### SwiftUI inputs, actions and semantic colors

The first layout of the SwiftUI collection view keeps the phone idiom while the hosting controller initializes the stepper. This avoids a second pass that can round fractional row positions differently. [List layout](../../native/phone_rows.m) checks the image, text, alignment and surrounding layers before moving a baseline. A shared vertical offset on the icon and title belongs to the app. A centered button can have a different height from its label. The adapter preserves the button background and touch area.

The [action adapter](../../native/phone_actions.m) adjusts plain body fields on the measured 3× phone profiles. The host measures 65 pixels and the reference measures 66. An empty placeholder and populated text have separate positioning paths. Border styles, secure fields, accessory views and other fonts keep their original measurements. Implicit SwiftUI confirmations use a neutral background and the dynamic label color. An explicit prominent style, tint, custom view, image or menu retains its existing treatment.

The [action checks](../../tests/action_rows.py) measure text and symbol pixels, exercise taps, save or dismiss the sheet and type after dismissal. They check the automatic confirmation in both appearances and after returning to light.

The [color adapter](../../native/phone_colors.m) checks the catalog method signatures, default palette, appearance, contrast, blend, gamut, semantic name and original monochrome components before substituting a phone role. It returns a new color and leaves unknown combinations alone. The [color checks](../../tests/color_roles.py) include explicit grays whose opacity matches the original desktop colors.

One shape style still diverges. SwiftUI on this host resolves `.separator` to the fourth foreground level. The phone resolves it independently. Changing the fourth foreground would damage legitimate content. The dedicated comparison records this known failure. A failure to launch, capture or match either observed color fails setup. Run with `APPSIM_STRICT_COLORS=1` to require exact iOS values for every separator. The standard and explicitly tinted UIKit list separators have separate tests.

### Inputs in scrolling navigation screens

A tap can land on a SwiftUI control inside a scrolled view even when there is no UIKit button at that point. The [contact adapter](../../native/contact_events.m) uses the window point for each recognizer lookup at the start of a gesture. Converting to each host's coordinates before lookup can apply the inset twice. The [overlap fixture](../../fixtures/Overlap/Overlap.swift) places a bordered button below two overlapping tiles. The [tests](../../tests/overlap.py) check the actual recipient, local coordinates and count for both taps and held pointers. They exercise the button before and after scrolling and leave both counters untouched on empty margins. A point inspection alone cannot prove delivery.

A scroll view may have a navigation bar inset in `adjustedContentInset` even when the corresponding `contentInset` is zero. Some keyboard handlers update the bottom inset and then limit both axes using only explicit insets. This can move an editor that was fully below the navigation bar behind that bar as the window rotates.

The [keyboard adapter](../../native/keyboard_layout.m) checks the nearest scrolling ancestor around a single will-change-frame notification. It preserves the previous vertical offset only when the editor was visible, the bottom inset changed, the owner clamped to the explicit upper limit, and restoring the offset leaves the editor above the keyboard. The window, editing view, scroll ancestor and top insets must agree across the callback. A different horizontal position, manual scrolling, paging, zooming and screens that opt out of automatic insets retain their own behavior.

The [scrolling fixture](../../fixtures/ScrollInput/ScrollInput.m) reports both sides of the listener's write, its effective insets and the resulting editor and insertion point. The [checks](../../tests/scroll_input.py) include a passive observer, a screen without automatic insets, deliberate scrolling and a first clamp occurring only on rotation. They compare geometry and the painted editor on both profiles.

### Keyboard feedback and editor traits

When a letter goes down, the touch keyboard draws a larger copy above the key. The preview stays within the horizontal safe area, uses the active theme and gives way to the accent strip. Releasing, cancelling or dragging outside removes it. It has no accessibility node or independent touch target. Secure editors suppress the preview. The [preview checks](../../tests/key_preview.py) inspect the pixels during contact, including the first and last columns and a landscape keyboard.

Two Shift taps within 350 ms enable Caps Lock. The Shift key becomes selected and reports `locked` until a single tap clears it or the keyboard is configured for a new editor. Word and sentence capitalization use a bounded look behind the caret. Sentence mode recognizes a newline or terminal punctuation followed by spacing. This is a local heuristic. Direct text entry through `type` and `fill` preserves the supplied case.

An editor that requests `enablesReturnKeyAutomatically` gets a disabled return key while empty. Its frame stays fixed. A tap or `key` request for Return then leaves the field and focus unchanged. A nonempty value enables the key. Both paths respect delegate vetoes. The [editor fixture](../../tests/keyboard_traits.py) checks pixels, actual submissions, multiline breaks, focus changes and secure redaction in Portuguese.

### Switching text fields

A touch outside the previous editor ends its pending text multi-tap sequence when the last contact has lifted. Otherwise the host can treat a quick return to that editor as a second tap and leave focus in the intervening field. The adapter only cancels the pending UIKit text recognizer. Taps within one editor, active contacts and app-defined recognizers retain their normal handling. The [modal keyboard check](../../tests/modal_keyboard.py) switches between standard, secure and custom inputs both rapidly and with a short dwell on the intervening field.

### Touch typing with accents

Hold A, C, E, I, N, O or U on the letter layout. The strip opens toward the middle of the keyboard. Slide horizontally and lift to insert the highlighted choice. Lifting over the original key inserts the base letter. Moving away from the strip and key before releasing discards the choice. The ASCII-only keyboard omits these variants.

An active selection temporarily changes the source key's accessibility value for an ordinary field. Secure fields omit this value. The visual strip can still appear in captured pixels. The [contact tests](../../tests/key_variants.py) cover both edges, two appearances, uppercase, secure input, disconnection and rotation. Short taps and selections pass through the same editing callbacks.

### Selection and clipboard

With the viewer focused on the phone, the left and right arrows move the caret or collapse an existing selection. Shift extends the selection. The editor supplies a visual step and the tokenizer verifies a character boundary. The [selection checks](../../tests/selection.py) cover joined emoji, decomposed accents, flags, Hebrew and an Arabic vowel mark. Some editors return a natural paragraph direction for both Latin and Hebrew. A repeated position from a visual step is a boundary. Mixed-direction layouts still depend on the editor's handling of caret affinity and have no paired iOS qualification.

⌘C, ⌘X and ⌘V use the current instance's clipboard. Copy and Cut are unavailable in a secure field. Cut and Paste respect the editor's delegate and can leave the app unchanged. Cut replaces exactly the selected range with an empty string, preserving spaces next to a whole word. The [editing contract](protocol.md#editing-keys) describes the supported content, request receipts and size limit.

### Holding space and delete

Hold space for 400 ms in a standard text field or text view. The key legends disappear. Moving horizontally by 12 points takes the same character step as an arrow key. If a range is selected, the first step collapses it to the requested side. It moves up to 32 characters in one event. It leaves marked text alone and does not implement vertical selection or cursor acceleration. Releasing restores the legends. A short tap inserts a space.

Holding delete in these editors starts after 400 ms and repeats about every 105 ms while the app accepts shorter text. Each proposal uses the same delegate path as a tap. Repetition stops when the user leaves the key, the selection reaches the beginning, the app vetoes a change, the field loses focus or the contact ends. Cancelling retains changes already delivered. After release the keyboard recalculates capitalization at the new insertion point.

The [held-key tests](../../tests/key_hold.py) measure visible legends, Unicode cursor positions, app callbacks and unchanged text after disconnection.

### Number and phone pads

The numeric layouts show grouped letters under digits 2 through 9. The letters are part of the painted keycap. Each digit still has a single hit target and its own numeric accessibility label. On the phone pad, tap + for the prefix or hold it and slide to select * or #. A decimal pad keeps the localized separator in that position. A plain number pad keeps the lower left cell empty.

The [dial pad checks](../../tests/dial_pad.py) examine the two rows of ink on each labeled cap in both orientations. They also check the digit actually received, held symbols, cancellation and a change to a different editor.

### Keyboards in a modal

The simulated keyboard attaches to the editor's window. A modal can own that window's accessibility list, even when every key is visible above the modal. The [reader](../../native/accessibility.m) checks the actual keyboard object and its center hit. If the panel belongs to the current first responder and the ordinary walk missed it, the reader includes the panel once. A matching identifier on an unrelated view is insufficient.

[Modal tests](../../tests/modal_keyboard.py) keep the background action hidden, find the keys in both tree projections, inspect a key at its center and type with it. Dismissing the keyboard leaves the modal open. A custom input view retires the previous keyboard and its occlusion. Support for a specific custom view still depends on the app.

## Supported orientations

The engine reads `UISupportedInterfaceOrientations` from the simulator
bundle. Phones prefer an iPhone-specific declaration to the shared list and
ignore iPad-only declarations. The tablet prefers iPad declarations and
ignores phone-only declarations. It starts upright if portrait is supported.
Otherwise it starts in landscape, preferring landscape right when both
sides are allowed. A left-only declaration reports landscape left to the
scene and the corresponding opposite device orientation. Both axes remain
available when there is no declaration for the selected family or shared list.

This profile has no upside-down axis. An explicit declaration with no
representable orientation is unsupported. A malformed list is an invalid
build. These checks cover the bundle declaration. They do not resolve
additional restrictions from a delegate or the currently presented controller.

The [orientation checks](../../tests/orientations.py) edit only temporary
copies. They verify initial size and side, a 3× landscape capture, independent
input, and rejection before a ticket is consumed. A portrait-only form keeps
its focused field, keys and geometry revision when rotation is refused.

The scene and its windows receive the phone idiom. Direct reads of
`UIDevice.userInterfaceIdiom`, `UIScreen.scale` and `UIScreen.nativeScale` by
the app executable or its embedded frameworks use the same profile. The
runtime gives UIKitCore, SwiftUI and SwiftUICore the profile scale when they
allocate backing layers. Otherwise text can be rendered at the host scale
and enlarged for a 3× capture. The host display and compositor retain their
own scale. A process-local launch argument turns off desktop font smoothing.
The phone model is also available in `SIMULATOR_MODEL_IDENTIFIER`, derived
from the same profile as the process-local machine name.

The host still runs Catalyst. Phone traits do not replace the host frameworks.
The [symbol row check](../../fixtures/SymbolRows/SymbolRows.swift) compares
plain text, standard symbols, a wrapped label, an explicit height and a
button that changes state. The [profile suite](../../tests/visual_profile.py)
also changes the text size and switches back. These measurements cover
specific layouts. Fractional glyph positions, status indicators and material
effects need independent comparisons.

### System symbol rendering

UIKit and SwiftUI can request a 3× system symbol and receive a vector
carrying a cached 2× bitmap. The [symbol adapter](../../native/phone_symbols.m)
copies only that fallback from the system symbol catalog and drops the
copy's cached bitmap. The host then draws the vector at the requested
scale. The shared catalog entry, other scale requests and app assets keep
their original resolution.

UIKit's vertical symbol alignment uses the pixel-rounded ascent and
descent of the system font. The adapter translates the measured desktop
pair to the phone pair only when the image is a system symbol with a
baseline and the expected scale. It preserves the baseline, horizontal
insets and rendering mode. It associates the calculated insets with the
individual rendition. A button can then request a new symbol size or
weight without inheriting the old geometry as a caller override. The tab
fixture also checks that an explicit alignment rectangle survives the
same operation. Both adapters check the method signatures before
installation and fall back to the host on an unknown interface.

The [symbol checks](../../tests/visual_profile.py) measure the delivered
SwiftUI bitmap dimensions and UIKit metrics on both profiles. They request
the same symbol at 3×, 1×, 2× and 3× again. A separate drawing uses the
app's own scale and insets. These checks cover the measured symbols and
configurations on the tested host. They do not compare every glyph path.

### UIKit label layout

For single lines of system text, the [label adapter](../../native/phone_labels.m)
checks the font's actual ascent, descent, size and display scale. For the
measured desktop face at 9–22 points and 3×, it uses the phone line height
and first baseline in physical pixels. Fitting, intrinsic size, single-line
text rectangles, baseline constraints and drawing use the same metrics.
A tab button can ask for a text rectangle before laying out its title.
The adapter preserves the measured width and origin and leaves a box
too short for the phone line untouched. UIKit still chooses and
draws the glyphs. Labels with mixed runs, attachments, custom line spacing,
font shrinking or measured wrapping keep the host's layout.

A vertical stack can round a label's origin to a whole point. The adapter
restores the fractional origins only if each change agrees with that
rounding and the views and default gaps account for the entire height.
Hidden children, custom gaps, non-fill layouts and transformed views
disqualify the stack.

The [label fixture](../../fixtures/Counter/labels.m) compares automatic and
fixed-height lines, including weighted and preferred fonts. Its [regression
test](../../tests/label_layout.py) checks sizes, the position of a guide
constrained to the first baseline and the vertical extent of the actual ink
in both columns. It does not establish parity for all fonts or scripts.

### SwiftUI list layout

For a SwiftUI list that expands a one-line body label around a leading
symbol, the adapter checks the host's vertical padding against the current
body font. It keeps the list's own proposed height only if the hosting
view also reports that height for both a minimum and a proposed fit.

The [row adapter](../../native/phone_rows.m) checks the completed hosting
view layout before positioning single-line body text on the phone
baseline. It recognizes the standard 52-point row at the default size
by the text insets, line box, layer order and measured system font. A
leading image can move up to the next pixel only when centered between
two pixels. The adapter leaves the cell size, trailing glyph and hit
area intact. The [symbol fixture](../../fixtures/SymbolRows/SymbolRows.swift)
checks the ink of four titles and three symbols at launch and after
a tap and a round trip through a larger text category. A matching row
frame alone cannot detect a baseline error.

SwiftUI can rebuild a Dynamic Type descriptor from just a style,
category and size. For that exact shape, the [font lookup](../../native/phone_profile.m)
restores the missing phone platform attribute on a copy. Core Text then
uses the phone's line advance. Named fonts, explicit sizes passed to the
constructor, transforms and descriptors with other attributes retain the
host lookup.

For a two- or three-line body label with a leading symbol, the adapter
reads the upper and lower insets separately. It centers the image on
the text block. A narrower fit distinguishes extra padding from a fixed
frame. For section footers the first line uses its rounded height and
subsequent lines use the short footnote advance. The private text host
retains enough room for its last line, even when the phone needs a pixel
less space for the whole section.

The [line fixture](../../fixtures/LineRows/LineRows.swift) expands and
collapses a label above a fixed frame, an asymmetric inset and section
notes. Its [checks](../../tests/line_rows.py) compare row frames, vertical
ink ranges and each visible line, including the last one in each footer.

The [form fixture](../../fixtures/FormRows/FormRows.swift) also covers
labeled switches and steppers. For a one-line body label the phone includes
the label in the row padding and centers the control within the result.
The adapter checks the control's intrinsic size, the hosting view's element
count and a narrower fit. A fixed frame does not grow when the text wraps.
For extra insets, the wrapped measurement must also agree with the text's
line spacing. The host must accept the final height. The control keeps its
own frame and hit region.

On the reference phone, the default switch and stepper rows measure 52
points. Insets of 20 points on both sides of the text give a height of
60⅓ points. A fixed 38-point frame with standard padding measures 68.
The [checks](../../tests/visual_profile.py) also exercise an independent
switch next to a text view and taps near the edges of the controls.
These rules depend on the host's SwiftUI cell and layer types. Other
arrangements, accessibility sizes and inconclusive measurements retain
the framework's fit.

Catalyst can resolve a UIKit color through `UIMacSystemColor` even when
the scene reports a phone idiom. The [phone palette](../../native/phone_colors.m)
handles known semantic names at the same resolution step as UIKit's other
dynamic color providers. It keeps the original fractional opacity for list
separators. Custom tints, unknown names and high-contrast variants stay
with the framework. The symbol row fixture checks the composited pixels
for both a standard and an explicitly tinted separator in light and dark
appearance. The palette is calibrated against the tested system version.

The standard sliding switch uses UIKit's dynamic system green for its
default on tint. The adapter only replaces the default getter on the
known visual element. The public tint properties, custom tints and
state transitions remain under UIKit control. The initial controls
fixture checks a default and a custom switch in light and dark modes.

The default text category is Large. The body text target is 17 points. The
runtime uses the phone text-style metrics and keeps the host window at one
point per layout point. Apps still choose their own fonts and content sizes.
The runtime hides the desktop title and separator when there is no installed
toolbar. UIKit resolves default controls from the traits. An explicit toolbar
or a custom control style remains the app's responsibility.

## What clients can measure

`geometry.visual` reports the current window's `idiom`, `horizontal` and
`vertical` size classes, `safeArea` by edge, `bodyPointSize`, `titlebar` and
`statusBarHeight`. Engines with a phone status region also report
`statusBarVisible`. The body value comes from the system text style for the
window traits. Individual labels can use different metrics. The titlebar can
be `absent`, `hidden`, `visible` or `toolbar`.

The app-facing status manager models the portrait bar as the area across
the key window above the safe content. That region is 62 or 59 points high
on the two phone profiles. Landscape and a controller that requests a hidden
bar produce an empty frame. A non-key overlay does not replace the active
controller. The top inset remains independent of the bar. The manager's
answer is a logical region. The engine draws no status icons into the app's
window or exported screenshots. Older versions may report only the host's
zero height.

A visible region can carry `statusBarStyle` with `automatic`, `light` or
`dark`. This is the app's foreground preference. The two controller chains
for visibility and style may end in different children. The viewer honors
an explicit style only on a clear, supported portrait region. Automatic
style and missing observations use the contrast of the decoded pixels.
The preference can change at the same geometry revision. The viewer reads
it again while streaming. A hidden bar, an app-drawn region or disabling
the device frame still suppresses the simulated symbols.

The main thread follows the app's active status controller, including a
delegated child or a full-screen presentation. Readers on a module queue
see the latest measurement published for their scene's manager. This can
lag the transition. The host's internal renderer keeps its own values.

Use points for tree frames and touches. Request an integer `scale` of 1, 2 or
3 in `shot`. The default is 1. Multiply each point coordinate by the returned
`shot.scale` to sample the PNG. For example, the point (40, 120) maps to
pixel (120, 360) at 3×. The screen's `geometry.scale` stays 3 even when
requesting a smaller image. After rotation, fetch a fresh tree and compare
its geometry revision to the capture before using coordinates. Also confirm
that the content has settled. A revision alone cannot identify a specific
animation frame.

## Local regression checks

These checks require the source checkout. Follow the local verification
instructions in `docs/rust-foundation/README.md` and build the optional
React Native fixture first to include its check.

```sh
cargo build --locked --release --bin appsim
bash fixtures/Counter/build.sh swift-uikit
bash fixtures/Counter/build.sh visual-profile
bash fixtures/Counter/build.sh labels
bash fixtures/LineRows/build.sh
bash fixtures/ActionRows/build.sh
bash fixtures/ColorRoles/build.sh
bash fixtures/StatusBar/build.sh
APPSIM_CLI="$PWD/target/release/appsim" python3 tests/status_bar.py
APPSIM_CLI="$PWD/target/release/appsim" python3 tests/label_layout.py
APPSIM_CLI="$PWD/target/release/appsim" python3 tests/line_rows.py
APPSIM_CLI="$PWD/target/release/appsim" python3 tests/action_rows.py
APPSIM_CLI="$PWD/target/release/appsim" python3 tests/color_roles.py
APPSIM_CLI="$PWD/target/release/appsim" python3 tests/visual_profile.py
```

The Swift fixture reads screen metrics, window insets, actual label fonts,
navigation bar height and the resolved style of a default switch when the
client queries its accessibility tree. Reading live values avoids reporting a
stale measurement from a prior layout pass.

The Dynamic Type test starts at Large, visits XL, XXL and XL again, and
returns to Large after each change. The body and footnote must track their
respective preferred sizes. The body frame must grow and then return to its
original position and size. A label that opts out of automatic changes must
remain at 17 points throughout. The test checks the visible label, its local
traits and the window independently.

A window can report the new category while its labels still use the old one.
Each `text_size` request saves the previous window traits and asks UIKit to
propagate the new traits synchronously on the main thread. The runtime then
checks automatic labels that still have the previous system font, skipping
different faces, custom sizes and mixed formatting. The suite waits for two
matching tree revisions within five seconds. It also sends changes back to
back without intervening tree reads to catch ordering errors.

The suite also compares marker pixels at three scales, taps the switch,
checks the result through both rotations, checks the smaller profile in
both orientations and rejects invalid capture scales. The optional React
Native case checks a 64-point marker and a JavaScript-driven color change
in a 3× PNG. A skipped case leaves that framework unverified.

One local run on the default profile measured body sizes of 17, 19 and 21
points at L, XL and XXL respectively. The footnote measured 13, 15 and 17
points. The body frame returned to 20 points high after each cycle. Both
phone profiles reported a sliding switch measuring 63 × 28 points and a
54-point navigation bar. These are host observations for this fixture.
The paired iOS comparison was skipped because there was no reference image.

## Waiting for a stable image

A quiet tree can describe a moving screen. The [motion fixture](../../fixtures/VisualMotion/main.m) animates a swatch without changing accessibility content. Its **Freeze** action produces a known final color. **Once** repaints for 800 ms before reaching the same state. The [SDK checks](../../tests/sdk_live.rs) require a timeout during continuous motion, an exact center color after freezing and the same PNG after the finite animation. An observer also checks a 2× capture against a second client's independent read.

Choose [stable capture](protocol.md#capture-and-video) for static states. Use the video channel for motion. A local byte match establishes repeatability for those observations. Visual fidelity to a separate runtime still requires a matched external capture.

## Comparing against iOS

The optional paired test accepts a trusted, unmodified portrait iOS screenshot
of the `visual-profile` fixture on the default phone at startup with the switch
off, the red marker, light appearance and Large text. Supply a 1206 × 2622
8-bit RGB or RGBA PNG up to 16 MiB. Use the same color space on both sides.
The test uses the local `ffmpeg` decoder and compares raw channel values
without color management.

```sh
APPSIM_CLI="$PWD/target/release/appsim" APPSIM_VISUAL_REFERENCE="$PWD/build/reference.png" \
  python3 tests/visual_profile.py PhoneProfile.test_paired_portrait_reference
```

Every differing pixel fails the paired test. It reports the count and maximum
channel delta separately for the top inset, content and bottom inset.
Differences in system chrome stay visible. Without a reference, this case is
skipped. A matching frame covers only this one state.

The [offline pair checker](../../tests/visual_pairs.py) accepts either phone profile in portrait or landscape at 3×. It compares the full image and five disjoint regions. The upper and lower bands include the corners. Side bands cover only rows inside the vertical safe area. The report includes pixel counts, maximum channel delta and a bounding rectangle in image pixels for each difference. It emits neither paths nor screen names.

Each capture consists of a static, noninterlaced RGB or RGBA PNG of up to 16 MiB and a JSON file of up to 16 KiB with the same stem. Both files must be readable. Supply exactly these fields.

| Field | Required value |
| --- | --- |
| `origin` | `ios-simulator` or `ios-device` for a reference. Use `appsim` for a local run. |
| `sha256` | Lowercase SHA-256 of this PNG. |
| `profile`, `orientation` | `iphone-17-pro` or `iphone-15-pro` and `portrait` or `landscape`. |
| `build`, `runtime` | The original app build identity, including its embedded JavaScript if present, and matched target runtime version. |
| `language`, `theme`, `text_size` | Language, `light` or `dark` and the selected content size. |
| `screen`, `state` | Stable names for the destination and exact interaction state. Exclude personal data. |
| `scale`, `color` | Integer `3` and either `srgb` or `display-p3`. Color metadata must also agree between the two files. |

All fields except `scale` are nonempty strings. Except for origin and digest, the metadata must agree. Use Python 3.10 or later. A zero exit means identical pixels, 1 means measured differences and 2 means invalid input. The provenance is a declaration by the collector. A digest binds a file to its manifest but cannot establish where it was captured.

```sh
python3 tests/visual_pairs.py --self-test
python3 tests/visual_pairs.py reference build/ios.json build/local.json
python3 tests/visual_pairs.py repeatability build/first.json build/second.json
```

Use `repeatability` for independent local captures of a stable screen. Two matching local captures cannot establish fidelity to iOS.

For a broader comparison, use the following procedure.

1. Match the app build, device profile, OS and SDK versions, locale, text
   category, appearance, orientation, data and navigation state. Record
   differences in the test report. Use disposable data.
2. Capture a stable frame on each side at the same pixel dimensions. Keep
   both original images. Resizing either image can conceal a layout error.
3. Compare safe-area edges, bar positions, control bounds, line breaks and
   baselines in points. Compare pixels separately for text, icons, controls
   and background materials. Report the number of differing pixels, maximum
   per-channel delta and any excluded regions for each screen.
4. Repeat with large text, dark appearance, landscape, a presented sheet and
   an active text field. Record input and resulting frames together. Check
   SwiftUI, UIKit, React Native and web content individually.

### Keyboard and accessory geometry

The key panel occupies 336 points in portrait and 209 in
landscape. In landscape the dismissal key occupies its own gutter above the
home gesture area. The full 44-point target stays inside the lateral safe area.
The keys send text to the focused input and expose stable identifiers.
Alphabetic, number, email, phone, URL and decimal layouts are available.
The Portuguese profile localizes labels and uses a decimal comma. The `look` reply
includes the current `keyboardFrame` in logical points. Hidden keyboards return
a zero rectangle. A hidden UIKit layout guide can still reserve the bottom
safe area. During rotation the panel follows the new window bounds. A frame
change for a visible keyboard does not imply a second show event.

An editor can supply a view above the keys. The [layout adapter](../../native/keyboard_layout.m) mounts the app's own unattached `inputAccessoryView` for a text field or text view. A 44-point bar on the default portrait profile changes the top of the occupied rectangle from 538 to 494 points. The first key stays at the same window position. The keyboard frame, layout guide and frame-change notifications include the bar. A direct edit handoff or a call to `reloadInputViews()` can resize, remove or replace it without a new show event. The number pad leaves the lower left cell empty. A submission button can come from the app.

The [UIKit fixture](../../tests/keyboard_accessory.py) checks the bar's visible pixels and button frames, the recipient of each tap, direct handoffs, rotation, dismissal and a height change from 44 to 68 points. The [React Native form](../../tests/react_form.py) uses both a JavaScript press handler and a toolbar item. Each increments its own counter. Neither requires a second synthetic Return event.

The adapter leaves a custom input view, a controller-supplied accessory or a view already hosted elsewhere under the app's control. It accepts positive finite heights that leave room for the key panel and the top inset in both orientations. Floating or detached input surfaces and sticky framework accessories without an active editor are outside this support.

The UIKit input fixture measures the constrained view, guide, keyboard keys
and change notifications. A SwiftUI fixture keeps a text field focused
while a sibling explicitly ignores the keyboard.
These checks establish local behavior for the two layout models. Prediction,
autocorrection, dictation, input method editors and the system emoji picker
are outside this implementation.

The viewer can add simulated status indicators to a clear portrait safe
area on phones or either orientation on tablets. An optional
[instance clock](tools.md#show-the-instance-time) follows time zone changes. Press ⌘I to disable them or ⌘B to remove all device decoration. Neither
the source H.264 frames nor the PNGs include this viewer layer. Exported
movies also omit the device artwork, status indicators and recording controls.
Status icons, the home indicator, hardware cutouts, host menus, materials,
web rendering and glyph rasterization can also differ. Record these differences
even when a comparison focuses on the app content. Passing the local checks
establishes the measured properties only.
