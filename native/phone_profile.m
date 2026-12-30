// Process-local display metrics for the profiles published by the engine.
#import "phone_fidelity.h"
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <unistd.h>

// Shared with the screen, keyboard, orientation and appearance adapters.
// The orientation policy can run before this constructor.
double phW = 402, phH = 874;
BOOL phLand;
long phStyle = UIUserInterfaceStyleLight;

typedef struct {
    int width, height;
    int top, bottom, landscapeSide, landscapeBottom;
    const char *machine;
    CGFloat displayRadius, periphery;
    CGFloat scale;
    UIUserInterfaceIdiom idiom;
    BOOL regularLandscapeWidth;
} PhoneProfile;

static const PhoneProfile profiles[] = {
    {402, 874, 62, 34, 62, 20, "iPhone18,1", 62, 152.0 / 3, 3, UIUserInterfaceIdiomPhone, NO},
    {393, 852, 59, 34, 59, 20, "iPhone16,1", 55, 48, 3, UIUserInterfaceIdiomPhone, NO},
    // Synthetic layouts have distinct machine strings. They do not stand
    // in for a measured hardware generation or imply peripheral support.
    {375, 667, 20, 0, 0, 0, "iPhone99,1", 0, 0, 2, UIUserInterfaceIdiomPhone, NO},
    {440, 956, 62, 34, 62, 20, "iPhone99,2", 62, 152.0 / 3, 3, UIUserInterfaceIdiomPhone, YES},
    {834, 1194, 24, 20, 0, 20, "iPad99,1", 18, 0, 2, UIUserInterfaceIdiomPad, YES},
};

static const PhoneProfile *profile;
static atomic_bool enabled;
// Font requests can arrive off the main thread. Only publish UIKit's
// process-lifetime constants so readers never race a release of the old value.
static _Atomic(CFStringRef) currentCategory;

static UIContentSizeCategory categoryForSize(NSString *size) {
    if (!size) return nil;
    return @{
        @"XS": UIContentSizeCategoryExtraSmall, @"S": UIContentSizeCategorySmall,
        @"M": UIContentSizeCategoryMedium, @"L": UIContentSizeCategoryLarge,
        @"XL": UIContentSizeCategoryExtraLarge, @"XXL": UIContentSizeCategoryExtraExtraLarge,
        @"XXXL": UIContentSizeCategoryExtraExtraExtraLarge,
        @"AccessibilityM": UIContentSizeCategoryAccessibilityMedium,
        @"AccessibilityL": UIContentSizeCategoryAccessibilityLarge,
        @"AccessibilityXL": UIContentSizeCategoryAccessibilityExtraLarge,
        @"AccessibilityXXL": UIContentSizeCategoryAccessibilityExtraExtraLarge,
        @"AccessibilityXXXL": UIContentSizeCategoryAccessibilityExtraExtraExtraLarge,
    }[size];
}

static UIContentSizeCategory contentSize(void) {
    return (__bridge UIContentSizeCategory)atomic_load(&currentCategory);
}

// Match the complete canonical geometry and machine prefix. The machine
// identifier itself contains a comma. Reject partial or mixed profiles.
static BOOL selectProfile(const char *value) {
    if (strnlen(value, 80) == 80) return NO;
    for (size_t i = 0; i < sizeof(profiles) / sizeof(profiles[0]); ++i) {
        const PhoneProfile *p = &profiles[i];
        char prefix[64];
        int length = snprintf(prefix, sizeof(prefix), "%d,%d,%d,%d,%d,%d,%s/",
                              p->width, p->height, p->top, p->bottom,
                              p->landscapeSide, p->landscapeBottom, p->machine);
        if (length <= 0 || (size_t)length >= sizeof(prefix) || strncmp(value, prefix, length)) continue;
        UIContentSizeCategory category = categoryForSize([NSString stringWithUTF8String:value + length]);
        if (!category) return NO;
        profile = p;
        phW = p->width;
        phH = p->height;
        atomic_store(&currentCategory, (__bridge CFStringRef)category);
        return YES;
    }
    return NO;
}

void appsim_select_display_profile(void) {
    const char *value = getenv("APPSIM_PHONE");
    const char *tablet = getenv("APPSIM_IPAD");
    @autoreleasepool {
        if (!value || !selectProfile(value)) _exit(75);
        // Constructors for phone-only adapters use the family flag even
        // before any scene exists. Reject mixed or malformed selections.
        if ((tablet && strcmp(tablet, "1")) ||
            ((tablet != NULL) != (profile->idiom == UIUserInterfaceIdiomPad))) _exit(75);
    }
}

CGFloat appsim_profile_scale(void) { return profile->scale; }
UIUserInterfaceIdiom appsim_profile_idiom(void) { return profile->idiom; }

#define INTERPOSE(local, system) \
    _Static_assert(__builtin_types_compatible_p(__typeof__(local), __typeof__(system)), \
                   "interposed function signature mismatch"); \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *replacement, *original; } hook_##system = \
        {(const void *)(local), (const void *)(system)}

static BOOL appCaller(void *address) {
    Dl_info image;
    return dladdr(address, &image) && image.dli_fname && strstr(image.dli_fname, "/app.app/");
}

static int phoneUname(struct utsname *info) {
    int status = uname(info);
    if (!status && enabled && appCaller(__builtin_return_address(0)))
        strlcpy(info->machine, profile->machine, sizeof(info->machine));
    return status;
}

static int phoneSysctl(const char *name, void *out, size_t *size, void *input, size_t inputSize) {
    if (!enabled || !name || strcmp(name, "hw.machine") || !appCaller(__builtin_return_address(0)))
        return sysctlbyname(name, out, size, input, inputSize);
    size_t required = strlen(profile->machine) + 1;
    if (out && (!size || *size < required)) {
        errno = size ? ENOMEM : EINVAL;
        return -1;
    }
    if (out) memcpy(out, profile->machine, required);
    if (size) *size = required;
    return 0;
}

INTERPOSE(phoneUname, uname);
INTERPOSE(phoneSysctl, sysctlbyname);

// CoreText uses its phone text-style metrics for platform zero. Both
// descriptor entry points and the size query must select the same table.
extern CTFontDescriptorRef CTFontDescriptorCreateWithTextStyle(CFStringRef, CFStringRef, CFStringRef);
extern CTFontDescriptorRef CTFontDescriptorCreateWithTextStyleAndAttributes(CFStringRef, CFStringRef,
                                                                           CFDictionaryRef);
extern CGFloat CTFontDescriptorGetTextStyleSize(CFStringRef, CFStringRef, long, CGFloat *, CGFloat *);
extern const CFStringRef kCTFontTextStylePlatformAttribute, kCTFontDescriptorLanguageAttribute;

static CTFontDescriptorRef phoneDescriptor(CFStringRef style, CFStringRef category,
                                          CFDictionaryRef attributes) {
    if (!enabled) return CTFontDescriptorCreateWithTextStyleAndAttributes(style, category, attributes);
    NSMutableDictionary *values = [(__bridge NSDictionary *)attributes mutableCopy] ?: [NSMutableDictionary new];
    values[(__bridge id)kCTFontTextStylePlatformAttribute] = @0;
    return CTFontDescriptorCreateWithTextStyleAndAttributes(style, category ?: atomic_load(&currentCategory),
                                                          (__bridge CFDictionaryRef)values);
}

static CTFontDescriptorRef phoneDescriptorForLanguage(CFStringRef style, CFStringRef category,
                                                     CFStringRef language) {
    if (!enabled) return CTFontDescriptorCreateWithTextStyle(style, category, language);
    NSDictionary *values = language ? @{(__bridge id)kCTFontDescriptorLanguageAttribute: (__bridge id)language} : nil;
    return phoneDescriptor(style, category, (__bridge CFDictionaryRef)values);
}

static CGFloat phoneTextSize(CFStringRef style, CFStringRef category, long platform,
                             CGFloat *weight, CGFloat *leading) {
    return CTFontDescriptorGetTextStyleSize(style, category, enabled ? 0 : platform, weight, leading);
}

INTERPOSE(phoneDescriptor, CTFontDescriptorCreateWithTextStyleAndAttributes);
INTERPOSE(phoneDescriptorForLanguage, CTFontDescriptorCreateWithTextStyle);
INTERPOSE(phoneTextSize, CTFontDescriptorGetTextStyleSize);

// SwiftUI can rebuild a dynamic system font from just its style, size
// category and point size. Without the platform attribute Core Text then
// scales desktop leading to the phone size. Keep every other descriptor
// attribute and let Core Text choose the leading from the phone table.
static CTFontRef phoneTextFont(CTFontDescriptorRef descriptor, CGFloat size,
                               const CGAffineTransform *matrix) {
    Dl_info image;
    if (!enabled || !descriptor || size != 0 || matrix ||
        !dladdr(__builtin_return_address(0), &image) || !image.dli_fname ||
        !strstr(image.dli_fname, "/SwiftUICore.framework/"))
        return CTFontCreateWithFontDescriptor(descriptor, size, matrix);

    NSDictionary *attributes = CFBridgingRelease(CTFontDescriptorCopyAttributes(descriptor));
    NSString *style = attributes[@"NSCTFontUIUsageAttribute"];
    if (attributes.count != 3 || ![style isKindOfClass:NSString.class] ||
        ![style hasPrefix:@"UICTFontTextStyle"] ||
        ![attributes[@"NSCTFontSizeCategoryAttribute"] isKindOfClass:NSNumber.class] ||
        ![attributes[(__bridge id)kCTFontSizeAttribute] isKindOfClass:NSNumber.class])
        return CTFontCreateWithFontDescriptor(descriptor, size, matrix);

    NSDictionary *platform = @{(__bridge id)kCTFontTextStylePlatformAttribute: @0};
    CTFontDescriptorRef local = CTFontDescriptorCreateCopyWithAttributes(
        descriptor, (__bridge CFDictionaryRef)platform);
    CTFontRef font = local ? CTFontCreateWithFontDescriptor(local, size, matrix) : NULL;
    if (local) CFRelease(local);
    return font ?: CTFontCreateWithFontDescriptor(descriptor, size, matrix);
}
INTERPOSE(phoneTextFont, CTFontCreateWithFontDescriptor);

static void applyTraits(id<UITraitOverrides> traits) {
    BOOL tablet = profile->idiom == UIUserInterfaceIdiomPad;
    BOOL wide = tablet || (phLand && profile->regularLandscapeWidth);
    traits.displayScale = profile->scale;
    traits.displayGamut = UIDisplayGamutP3;
    traits.horizontalSizeClass = wide ? UIUserInterfaceSizeClassRegular : UIUserInterfaceSizeClassCompact;
    traits.verticalSizeClass = phLand && !tablet ? UIUserInterfaceSizeClassCompact : UIUserInterfaceSizeClassRegular;
    traits.preferredContentSizeCategory = contentSize();
    traits.userInterfaceStyle = phStyle;
}

void phone_traits(UIWindowScene *scene) {
    if (!enabled) return;
    applyTraits(scene.traitOverrides);
    // A window can compute its own size class independently of the scene.
    for (UIWindow *window in scene.windows) applyTraits(window.traitOverrides);
}

void phone_resize(UIWindowScene *scene) {
    if (!enabled) return;
    CGSize size = phLand ? CGSizeMake(phH, phW) : CGSizeMake(phW, phH);
    UISceneSizeRestrictions *restrictions = scene.sizeRestrictions;
    // Release both old limits before fixing the scene in its new orientation.
    restrictions.minimumSize = CGSizeMake(200, 200);
    restrictions.maximumSize = CGSizeMake(1400, 1400);
    restrictions.maximumSize = size;
    restrictions.minimumSize = size;
    phone_traits(scene);
}

void phone_text(UIWindowScene *scene, NSString *size) {
    if (!enabled) return;
    UIContentSizeCategory category = categoryForSize(size);
    if (!category) return;
    atomic_store(&currentCategory, (__bridge CFStringRef)category);
    phone_traits(scene);
    [NSNotificationCenter.defaultCenter postNotificationName:UIContentSizeCategoryDidChangeNotification
                                                     object:UIApplication.sharedApplication
                                                   userInfo:@{UIContentSizeCategoryNewValueKey: category}];
}

typedef struct {
    CGSize topLeft, bottomLeft, bottomRight, topRight;
} PhoneCorners;

static UIEdgeInsets safeArea(void) {
    if (phLand) {
        CGFloat top = profile->idiom == UIUserInterfaceIdiomPad ? profile->top : 0;
        return UIEdgeInsetsMake(top, profile->landscapeSide, profile->landscapeBottom,
                                profile->landscapeSide);
    }
    return UIEdgeInsetsMake(profile->top, 0, profile->bottom, 0);
}

static PhoneCorners safeCorners(void) {
    UIEdgeInsets area = safeArea();
    return (PhoneCorners){{area.left, area.top}, {area.left, area.bottom},
                          {area.right, area.bottom}, {area.right, area.top}};
}

// UIKit's private corner structure has its own tag. Compare all four
// nested CGSize encodings, allowing just the outer tag to differ.
static BOOL matchesResult(const char *actual, const char *expected) {
    if (!strcmp(actual, expected)) return YES;
    if (*actual != '{' || strcmp(expected, @encode(PhoneCorners))) return NO;
    const char *fields = strchr(actual, '=');
    return fields && !strcmp(fields, strchr(expected, '='));
}

static Method checkedMethod(Class target, SEL selector, const char *result,
                            unsigned count, const char *const arguments[]) {
    Method method = class_getInstanceMethod(target, selector);
    if (!method || !method_getImplementation(method) || method_getNumberOfArguments(method) != count + 2)
        return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || !matchesResult(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NULL;
    for (unsigned i = 0; i < count; ++i) {
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NULL;
    }
    return method;
}

static void install(Class target, Method method, id block) {
    if (!method) return;
    // Add an override on the target if the method was inherited.
    class_replaceMethod(target, method_getName(method), imp_implementationWithBlock(block),
                        method_getTypeEncoding(method));
}

static void installGetter(Class target, SEL selector, const char *result, id block) {
    install(target, checkedMethod(target, selector, result, 0, NULL), block);
}

static void installSafeArea(void) {
    Class scene = UIWindowScene.class;
    const char *args[] = {@encode(UIInterfaceOrientation), @encode(BOOL), @encode(NSInteger)};
    installGetter(scene, NSSelectorFromString(@"_safeAreaCornerInsets"), @encode(PhoneCorners),
                  ^PhoneCorners(__unused UIWindowScene *s) { return safeCorners(); });

    SEL corners = NSSelectorFromString(@"_safeAreaCornerInsetsForInterfaceOrientation:");
    SEL edges = NSSelectorFromString(@"_safeAreaInsetsForInterfaceOrientation:");
    install(scene, checkedMethod(scene, corners, @encode(PhoneCorners), 1, args),
            ^PhoneCorners(__unused UIWindowScene *s, __unused UIInterfaceOrientation orientation) {
        return safeCorners();
    });
    install(scene, checkedMethod(scene, edges, @encode(UIEdgeInsets), 1, args),
            ^UIEdgeInsets(__unused UIWindowScene *s, __unused UIInterfaceOrientation orientation) {
        return safeArea();
    });

    corners = NSSelectorFromString(@"_safeAreaCornerInsetsForInterfaceOrientation:statusBarHidden:");
    edges = NSSelectorFromString(@"_safeAreaInsetsForInterfaceOrientation:statusBarHidden:");
    install(scene, checkedMethod(scene, corners, @encode(PhoneCorners), 2, args),
            ^PhoneCorners(__unused UIWindowScene *s, __unused UIInterfaceOrientation orientation,
                          __unused BOOL hidden) { return safeCorners(); });
    install(scene, checkedMethod(scene, edges, @encode(UIEdgeInsets), 2, args),
            ^UIEdgeInsets(__unused UIWindowScene *s, __unused UIInterfaceOrientation orientation,
                          __unused BOOL hidden) { return safeArea(); });

    corners = NSSelectorFromString(@"_safeAreaCornerInsetsForInterfaceOrientation:statusBarHidden:statusBarAxis:");
    edges = NSSelectorFromString(@"_safeAreaInsetsForInterfaceOrientation:statusBarHidden:statusBarAxis:");
    install(scene, checkedMethod(scene, corners, @encode(PhoneCorners), 3, args),
            ^PhoneCorners(__unused UIWindowScene *s, __unused UIInterfaceOrientation orientation,
                          __unused BOOL hidden, __unused NSInteger axis) { return safeCorners(); });
    install(scene, checkedMethod(scene, edges, @encode(UIEdgeInsets), 3, args),
            ^UIEdgeInsets(__unused UIWindowScene *s, __unused UIInterfaceOrientation orientation,
                          __unused BOOL hidden, __unused NSInteger axis) { return safeArea(); });
}

static void invalidateArea(UIWindow *window, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    Method method = checkedMethod(object_getClass(window), selector, @encode(void), 0, NULL);
    if (method) ((void (*)(id, SEL))method_getImplementation(method))(window, selector);
}

static BOOL hasVisibleTabs(UIViewController *controller, UIWindow *window,
                           NSUInteger depth, NSUInteger *remaining) {
    if (!*remaining || depth > 32 || controller.viewIfLoaded.window != window) return NO;
    --*remaining;
    if ([controller isKindOfClass:UITabBarController.class]) {
        UITabBar *bar = ((UITabBarController *)controller).tabBar;
        if (!bar.hidden && bar.window == window) return YES;
    }
    for (UIViewController *child in controller.childViewControllers) {
        if (hasVisibleTabs(child, window, depth + 1, remaining)) return YES;
        if (!*remaining) return NO;
    }
    return hasVisibleTabs(controller.presentedViewController, window, depth + 1, remaining);
}

// UIKit resolves a child controller's safe area before its tab bar has
// changed height. Allow one more calculation once the host has resized.
// Each explicit turn supersedes a pending pass, including a rapid round trip.
static char turnKey;
static void finishTabRotation(UIWindow *window, NSObject *turn, CGSize expected, unsigned retries) {
    if (objc_getAssociatedObject(window, &turnKey) != turn) return;
    if (!CGSizeEqualToSize(window.bounds.size, expected) && retries && window.windowScene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 60), dispatch_get_main_queue(), ^{
            finishTabRotation(window, turn, expected, retries - 1);
        });
        return;
    }
    objc_setAssociatedObject(window, &turnKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!CGSizeEqualToSize(window.bounds.size, expected) || window.hidden || !window.windowScene) return;
    NSUInteger remaining = 512;
    if (!hasVisibleTabs(window.rootViewController, window, 0, &remaining)) return;
    [window layoutIfNeeded];
    invalidateArea(window, @"_sceneSettingsSafeAreaInsetsDidChange");
    [window setNeedsLayout];
    [window layoutIfNeeded];
}

void phone_turn(UIWindowScene *scene, BOOL landscape) {
    if (!enabled) return;
    phLand = landscape;
    phone_resize(scene);
    [NSNotificationCenter.defaultCenter postNotificationName:UIDeviceOrientationDidChangeNotification
                                                     object:UIDevice.currentDevice];
    CGSize expected = landscape ? CGSizeMake(phH, phW) : CGSizeMake(phW, phH);
    for (UIWindow *window in scene.windows) {
        invalidateArea(window, @"_sceneSettingsSafeAreaInsetsDidChange");
        invalidateArea(window, @"_sceneSettingsSafeAreaCornerInsetsDidChange");
        [window setNeedsLayout];
        NSObject *turn = [NSObject new];
        objc_setAssociatedObject(window, &turnKey, turn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_async(dispatch_get_main_queue(), ^{
            finishTabRotation(window, turn, expected, 24);
        });
    }
}

// On the desktop host the floating tab provider reserves the full
// window inset below the platter. On the phone it uses a smaller margin
// for both measurement and layout. Keep that margin local to the provider.
@protocol PhoneTabProvider
- (UITabBar *)tabBar;
@end

// Nested measurements restore the enclosing container, even on exceptions.
static _Thread_local void *tabContainer;

static void *floatingContainer(id<PhoneTabProvider> provider) {
    if (phLand || !NSThread.isMainThread) return NULL;
    UITabBar *bar = provider.tabBar;
    if (![bar isKindOfClass:UITabBar.class] || !CGAffineTransformIsIdentity(bar.transform)) return NULL;
    UIView *parent = bar.superview;
    if (fabs(parent.bounds.size.width - phW) >= 1) return NULL;
    return (__bridge void *)parent;
}

static void installTabLayout(void) {
    Class provider = objc_getClass("UIKit._UITabBarVisualProvider_Floating");
    Class parent = objc_getClass("_UITouchPassthroughView");
    if (!provider || !parent) return;
    SEL fit = NSSelectorFromString(@"intrinsicContentSizeGivenSize:");
    SEL layout = @selector(layoutSubviews);
    SEL area = @selector(safeAreaInsets);
    const char *args[] = { @encode(CGSize) };
    Method measure = checkedMethod(provider, fit, @encode(CGSize), 1, args);
    Method place = checkedMethod(provider, layout, @encode(void), 0, NULL);
    Method insets = checkedMethod(parent, area, @encode(UIEdgeInsets), 0, NULL);
    if (!measure || !place || !insets || !checkedMethod(provider, @selector(tabBar), @encode(id), 0, NULL))
        return;
    UIEdgeInsets (*get)(UIView *, SEL) = (void *)method_getImplementation(insets);
    CGSize (*size)(id, SEL, CGSize) = (void *)method_getImplementation(measure);
    void (*arrange)(id, SEL) = (void *)method_getImplementation(place);
    install(parent, insets, ^UIEdgeInsets(UIView *view) {
        UIEdgeInsets result = get(view, area);
        if (tabContainer == (__bridge void *)view && result.bottom == profile->bottom)
            result.bottom = 21;
        return result;
    });
    install(provider, measure, ^CGSize(id target, CGSize proposed) {
        void *previous = tabContainer;
        tabContainer = floatingContainer(target);
        @try { return size(target, fit, proposed); }
        @finally { tabContainer = previous; }
    });
    install(provider, place, ^void(id target) {
        void *previous = tabContainer;
        tabContainer = floatingContainer(target);
        @try { arrange(target, layout); }
        @finally { tabContainer = previous; }
    });
}

static void installPhoneGetters(void) {
    // Modern clients read scene.effectiveGeometry, including when deciding
    // which sensor axis to crop for a still photo.
    for (Class type in @[UIWindowScene.class, UIWindowSceneGeometry.class]) {
        installGetter(type, @selector(interfaceOrientation), @encode(UIInterfaceOrientation),
                      ^UIInterfaceOrientation(__unused id object) {
            return appsim_interface_orientation();
        });
    }
    installGetter(UIDevice.class, @selector(orientation), @encode(UIDeviceOrientation),
                  ^UIDeviceOrientation(__unused UIDevice *device) {
        return phLand ? appsim_landscape_device() : UIDeviceOrientationPortrait;
    });
    installGetter(UIViewController.class, NSSelectorFromString(@"_sceneSystemMinimumMargin"), @encode(CGFloat),
                  ^CGFloat(__unused UIViewController *controller) { return phW < 414 ? 16 : 20; });
    // The screen reports the cutout above and below in interface
    // coordinates. Scene and physical display report only the native top.
    installGetter(UIScreen.class, NSSelectorFromString(@"_peripheryInsets"), @encode(UIEdgeInsets),
                  ^UIEdgeInsets(__unused UIScreen *screen) {
        CGFloat inset = profile->periphery;
        return phLand ? UIEdgeInsetsMake(0, inset, 0, inset) : UIEdgeInsetsMake(inset, 0, inset, 0);
    });
    id nativeInsets = ^UIEdgeInsets(__unused id receiver) {
        return UIEdgeInsetsMake(profile->periphery, 0, 0, 0);
    };
    installGetter(UIScreen.class, NSSelectorFromString(@"_displayPeripheryInsets"),
                  @encode(UIEdgeInsets), nativeInsets);
    installGetter(UIWindowScene.class, NSSelectorFromString(@"_peripheryInsets"),
                  @encode(UIEdgeInsets), nativeInsets);
    for (NSString *name in @[@"_displayCornerRadius", @"_displayCornerRadiusIgnoringZoom",
                             @"_traitCollectionDisplayCornerRadius"]) {
        installGetter(UIScreen.class, NSSelectorFromString(name), @encode(CGFloat),
                      ^CGFloat(__unused UIScreen *screen) { return profile->displayRadius; });
    }
    installGetter(UIApplication.class, @selector(preferredContentSizeCategory), @encode(id),
                  ^UIContentSizeCategory(__unused UIApplication *application) { return contentSize(); });
}

__attribute__((constructor)) static void installPhoneProfile(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    @autoreleasepool {
        // The control constructor selects the profile before UIScreen.scale
        // can be cached. The remaining UIKit hooks follow the normal order.
        if (!profile) _exit(75);
        if (setenv("SIMULATOR_MODEL_IDENTIFIER", profile->machine, 1)) _exit(75);
        const char *appearance = getenv("APPSIM_LOOK");
        if (appearance && !strcmp(appearance, "dark")) phStyle = UIUserInterfaceStyleDark;
        enabled = true;
        [NSNotificationCenter.defaultCenter addObserverForName:UISceneWillConnectNotification
                                                        object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                if (profile->idiom != UIUserInterfaceIdiomPhone || profile->scale != 3) return;
                appsim_phone_install_rows();
                appsim_phone_install_actions();
            });
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification
                                                        object:nil queue:nil usingBlock:^(NSNotification *note) {
            UIWindow *window = note.object;
            if ([window isKindOfClass:UIWindow.class]) applyTraits(window.traitOverrides);
        }];
        installSafeArea();
        installPhoneGetters();
        if (profile->idiom == UIUserInterfaceIdiomPhone && profile->bottom > 0) installTabLayout();
    }
}
