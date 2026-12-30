#import "display_accessibility.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <stdatomic.h>

typedef NS_ENUM(NSUInteger, DisplayPreference) {
    ReduceMotion, ReduceTransparency, BoldText, IncreaseContrast,
    // Application status queries. No service, input routing or system
    // color filter is started by setting these flags.
    VoiceOver, SwitchControl, AssistiveTouch, SpeakScreen, SpeakSelection,
    GuidedAccess, InvertColors, Grayscale, PreferenceCount
};
typedef NS_ENUM(int, DisplayMode) { FollowSystem, ForceOff, ForceOn, ModeCount };

// dyld leaves references from the interposing image bound to UIKit. Consult
// those original functions on each system read, including after a reset.
static const struct {
    NSString *__unsafe_unretained name;
    BOOL (*systemValue)(void);
    NSNotificationName const __strong *notification;
} preferences[PreferenceCount] = {
    [ReduceMotion] = {@"reduce_motion", UIAccessibilityIsReduceMotionEnabled,
                      &UIAccessibilityReduceMotionStatusDidChangeNotification},
    [ReduceTransparency] = {@"reduce_transparency", UIAccessibilityIsReduceTransparencyEnabled,
                            &UIAccessibilityReduceTransparencyStatusDidChangeNotification},
    [BoldText] = {@"bold_text", UIAccessibilityIsBoldTextEnabled,
                  &UIAccessibilityBoldTextStatusDidChangeNotification},
    [IncreaseContrast] = {@"increase_contrast", UIAccessibilityDarkerSystemColorsEnabled,
                          &UIAccessibilityDarkerSystemColorsStatusDidChangeNotification},
    [VoiceOver] = {@"voice_over", UIAccessibilityIsVoiceOverRunning,
                   &UIAccessibilityVoiceOverStatusDidChangeNotification},
    [SwitchControl] = {@"switch_control", UIAccessibilityIsSwitchControlRunning,
                       &UIAccessibilitySwitchControlStatusDidChangeNotification},
    [AssistiveTouch] = {@"assistive_touch", UIAccessibilityIsAssistiveTouchRunning,
                        &UIAccessibilityAssistiveTouchStatusDidChangeNotification},
    [SpeakScreen] = {@"speak_screen", UIAccessibilityIsSpeakScreenEnabled,
                     &UIAccessibilitySpeakScreenStatusDidChangeNotification},
    [SpeakSelection] = {@"speak_selection", UIAccessibilityIsSpeakSelectionEnabled,
                        &UIAccessibilitySpeakSelectionStatusDidChangeNotification},
    [GuidedAccess] = {@"guided_access", UIAccessibilityIsGuidedAccessEnabled,
                      &UIAccessibilityGuidedAccessStatusDidChangeNotification},
    [InvertColors] = {@"invert_colors", UIAccessibilityIsInvertColorsEnabled,
                      &UIAccessibilityInvertColorsStatusDidChangeNotification},
    [Grayscale] = {@"grayscale", UIAccessibilityIsGrayscaleEnabled,
                   &UIAccessibilityGrayscaleStatusDidChangeNotification},
};
static NSString *const modeNames[ModeCount] = {
    [FollowSystem] = @"system", [ForceOff] = @"off", [ForceOn] = @"on"
};
static _Atomic(DisplayMode) modes[PreferenceCount];

static BOOL effectiveValue(DisplayPreference key, DisplayMode mode) {
    return mode == FollowSystem ? preferences[key].systemValue() : mode == ForceOn;
}

BOOL appsim_reduce_motion(void) {
    return effectiveValue(ReduceMotion, atomic_load(&modes[ReduceMotion]));
}

// A mounted SwiftUI view reads motion and transparency below the public
// UIKit getters. Preserve each entry point's original implementation in
// system mode. Calling UIKit again from inside an AX read could recurse.
// The lower-level readers are optional, and no system setter is imported.
extern Boolean _AXSReduceMotionEnabled(void) __attribute__((weak_import));
extern Boolean _AXSEnhanceBackgroundContrastEnabled(void) __attribute__((weak_import));

#define INTERPOSE_PREFERENCE(type, key, original) \
    static type read_##original(void) { \
        DisplayMode mode = atomic_load(&modes[key]); \
        return mode == FollowSystem ? original() : mode == ForceOn; \
    } \
    _Static_assert(__builtin_types_compatible_p(__typeof__(read_##original), __typeof__(original)), \
                   "accessibility getter signature mismatch"); \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *replacement, *system; } hook_##original = \
        {(const void *)read_##original, (const void *)original}

INTERPOSE_PREFERENCE(BOOL, ReduceMotion, UIAccessibilityIsReduceMotionEnabled);
INTERPOSE_PREFERENCE(BOOL, ReduceTransparency, UIAccessibilityIsReduceTransparencyEnabled);
INTERPOSE_PREFERENCE(BOOL, BoldText, UIAccessibilityIsBoldTextEnabled);
INTERPOSE_PREFERENCE(BOOL, IncreaseContrast, UIAccessibilityDarkerSystemColorsEnabled);
INTERPOSE_PREFERENCE(BOOL, VoiceOver, UIAccessibilityIsVoiceOverRunning);
INTERPOSE_PREFERENCE(BOOL, SwitchControl, UIAccessibilityIsSwitchControlRunning);
INTERPOSE_PREFERENCE(BOOL, AssistiveTouch, UIAccessibilityIsAssistiveTouchRunning);
INTERPOSE_PREFERENCE(BOOL, SpeakScreen, UIAccessibilityIsSpeakScreenEnabled);
INTERPOSE_PREFERENCE(BOOL, SpeakSelection, UIAccessibilityIsSpeakSelectionEnabled);
INTERPOSE_PREFERENCE(BOOL, GuidedAccess, UIAccessibilityIsGuidedAccessEnabled);
INTERPOSE_PREFERENCE(BOOL, InvertColors, UIAccessibilityIsInvertColorsEnabled);
INTERPOSE_PREFERENCE(BOOL, Grayscale, UIAccessibilityIsGrayscaleEnabled);
INTERPOSE_PREFERENCE(Boolean, ReduceMotion, _AXSReduceMotionEnabled);
INTERPOSE_PREFERENCE(Boolean, ReduceTransparency, _AXSEnhanceBackgroundContrastEnabled);

// Only change traits still owned by this adapter. Scene and window choices
// made by the app take precedence, and descendants inherit normally.
static BOOL syncTrait(UIWindow *window, DisplayPreference key, UINSIntegerTrait trait,
                      NSInteger off, NSInteger on) {
    static char markers[PreferenceCount];
    const void *marker = &markers[key];
    id stamp = objc_getAssociatedObject(window, marker);
    DisplayMode mode = atomic_load(&modes[key]);
    if (!stamp && mode == FollowSystem) return NO;
    if (stamp == NSNull.null) {
        if (mode == FollowSystem)
            objc_setAssociatedObject(window, marker, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }

    NSNumber *owned = stamp;
    id<UITraitOverrides> overrides = window.traitOverrides;
    BOOL present = [overrides containsTrait:trait];
    if (owned && (!present || [overrides valueForNSIntegerTrait:trait] != owned.integerValue)) {
        // An app may deliberately remove a trait. Do not recreate it when
        // another preference changes or when this window becomes visible.
        objc_setAssociatedObject(window, marker, mode == FollowSystem ? nil : NSNull.null,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }
    if (!owned && present) return NO;
    if (mode == FollowSystem || [window.windowScene.traitOverrides containsTrait:trait]) {
        if (!owned) return NO;
        objc_setAssociatedObject(window, marker, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [overrides removeTrait:trait];
    } else {
        NSInteger desired = mode == ForceOn ? on : off;
        if (owned && owned.integerValue == desired) return NO;
        objc_setAssociatedObject(window, marker, @(desired), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [overrides setNSIntegerValue:desired forTrait:trait];
    }
    return YES;
}

static void syncWindow(UIWindow *window) {
    BOOL changed = syncTrait(window, BoldText, UITraitLegibilityWeight.class,
                             UILegibilityWeightRegular, UILegibilityWeightBold);
    changed |= syncTrait(window, IncreaseContrast, UITraitAccessibilityContrast.class,
                         UIAccessibilityContrastNormal, UIAccessibilityContrastHigh);
    if (changed) [window updateTraitsIfNeeded];
}

static void syncWindows(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification
                                                        object:nil queue:nil usingBlock:^(NSNotification *note) {
            UIWindow *window = note.object;
            if (NSThread.isMainThread && [window isKindOfClass:UIWindow.class]) syncWindow(window);
        }];
    });
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) syncWindow(window);
    }
}

// Keep the original four display fields separate on the wire. Older
// readers require that dictionary to have exactly four entries.
static AppsimPreferenceGroup groupFor(DisplayPreference key) {
    return key < VoiceOver ? AppsimDisplaySettings : AppsimAccessibilityStatus;
}

BOOL appsim_preference_set(AppsimPreferenceGroup group, NSString *name, NSString *value) {
    if (!NSThread.isMainThread || ![name isKindOfClass:NSString.class] ||
        ![value isKindOfClass:NSString.class]) return NO;
    DisplayPreference key = 0;
    while (key < PreferenceCount && ![name isEqualToString:preferences[key].name]) key++;
    if (key == PreferenceCount || groupFor(key) != group) return NO;
    DisplayMode mode = 0;
    while (mode < ModeCount && ![value isEqualToString:modeNames[mode]]) mode++;
    if (mode == ModeCount) return NO;

    DisplayMode old = atomic_load(&modes[key]);
    if (old == mode) return YES;
    BOOL previous = effectiveValue(key, old);
    atomic_store(&modes[key], mode);
    if (key == BoldText || key == IncreaseContrast) syncWindows();
    if (previous != effectiveValue(key, mode)) {
        [NSNotificationCenter.defaultCenter postNotificationName:*preferences[key].notification object:nil];
    }
    return YES;
}

NSDictionary<NSString *, NSDictionary *> *appsim_preferences(AppsimPreferenceGroup group) {
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    for (DisplayPreference key = 0; key < PreferenceCount; key++) {
        if (groupFor(key) != group) continue;
        DisplayMode mode = atomic_load(&modes[key]);
        state[preferences[key].name] = @{
            @"value": modeNames[mode],
            @"enabled": @(effectiveValue(key, mode)),
        };
    }
    return state.copy;
}
