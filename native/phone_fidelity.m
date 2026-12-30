#import "phone_fidelity.h"
#import "presentation_method.h"
#import <UIKit/NSToolbar+UIKitAdditions.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdatomic.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

// A framework that caches UIScreen.scale at startup needs the same answer
// as the selected profile's trait scale and native bounds.
// UIKit and SwiftUI rasterize text into backing layers before capture.
// AppKit and the compositor still use the host display scale.
static IMP originalScale;
static IMP originalNativeScale;
static IMP originalIdiom;
static IMP originalFrame;
static IMP originalHidden;

extern double phW, phH;
extern BOOL phLand;
static BOOL preferLeft;

static void configureOrientation(void) {
    const char *policy = getenv("APPSIM_ORIENTATIONS");
    if (!policy) _exit(75);
    BOOL left = !strcmp(policy, "landscape-left");
    phLand = left || !strcmp(policy, "landscape-right");
    preferLeft = left || !strcmp(policy, "both-left");
    if (!phLand && !preferLeft && strcmp(policy, "portrait") && strcmp(policy, "both-right"))
        _exit(75);
    unsetenv("APPSIM_ORIENTATIONS");
}

UIInterfaceOrientation appsim_interface_orientation(void) {
    return phLand ? appsim_landscape_interface() : UIInterfaceOrientationPortrait;
}

UIInterfaceOrientation appsim_landscape_interface(void) {
    return preferLeft ? UIInterfaceOrientationLandscapeLeft : UIInterfaceOrientationLandscapeRight;
}

UIDeviceOrientation appsim_landscape_device(void) {
    return preferLeft ? UIDeviceOrientationLandscapeRight : UIDeviceOrientationLandscapeLeft;
}

static BOOL appCaller(void *address) {
    Dl_info image;
    return dladdr(address, &image) && image.dli_fname && strstr(image.dli_fname, "/app.app/");
}

// dladdr also searches the symbol table, even though scale needs only
// the image path. Cache the decision for hot call sites, never the scale
// or a dyld-owned string. An unloaded image can leave its address to a
// different caller. Invalidate every thread's entries before reuse.
static atomic_uint_fast64_t imageGeneration;

static void imageRemoved(__unused const struct mach_header *header, __unused intptr_t slide) {
    atomic_fetch_add_explicit(&imageGeneration, 1, memory_order_release);
}

static BOOL usesProfileScale(void *caller) {
    typedef struct { void *caller; uint64_t generation; BOOL profile; } Site;
    enum { capacity = 8 };
    static _Thread_local Site sites[capacity];
    static _Thread_local unsigned next;
    uint64_t generation = atomic_load_explicit(&imageGeneration, memory_order_acquire);
    for (unsigned i = 0; i < capacity; i++) {
        if (sites[i].caller == caller && sites[i].generation == generation) return sites[i].profile;
    }
    Dl_info image;
    if (!dladdr(caller, &image) || !image.dli_fname) return NO;
    const char *path = image.dli_fname;
    BOOL profile = strstr(path, "/app.app/") || strstr(path, "/SwiftUI.framework/") ||
                   strstr(path, "/SwiftUICore.framework/") || strstr(path, "/UIKitCore.framework/");
    sites[next++ % capacity] = (Site){caller, generation, profile};
    return profile;
}

static CGFloat screenScale(UIScreen *screen, SEL selector) {
    if (usesProfileScale(__builtin_return_address(0))) return appsim_profile_scale();
    IMP original = selector == @selector(nativeScale) ? originalNativeScale : originalScale;
    return ((CGFloat (*)(id, SEL))original)(screen, selector);
}

static UIUserInterfaceIdiom deviceIdiom(UIDevice *device, SEL selector) {
    if (appCaller(__builtin_return_address(0))) return appsim_profile_idiom();
    return ((UIUserInterfaceIdiom (*)(id, SEL))originalIdiom)(device, selector);
}

// The two preferences may be delegated to different children. Start each
// walk at the root and let a capturing presentation supersede its presenter.
static UIViewController *statusOwner(UIViewController *controller, BOOL style) {
    UIViewController *path[32];
    for (NSUInteger depth = 0; depth < sizeof(path) / sizeof(path[0]); ++depth) {
        // Keep the current controller's visibility on a malformed chain.
        // An ambiguous style is optional and must not be guessed.
        for (NSUInteger i = 0; i < depth; ++i)
            if (path[i] == controller) return style ? nil : controller;
        path[depth] = controller;
        UIViewController *next = controller.presentedViewController;
        if (!next || next.isBeingDismissed ||
            !(next.modalPresentationCapturesStatusBarAppearance ||
              next.modalPresentationStyle == UIModalPresentationFullScreen ||
              next.modalPresentationStyle == UIModalPresentationOverFullScreen)) {
            next = style ? controller.childViewControllerForStatusBarStyle
                         : controller.childViewControllerForStatusBarHidden;
        }
        if (!next) return controller;
        controller = next;
    }
    return style ? nil : controller;
}

static NSString *statusStyle(UIViewController *root, NSDictionary *info, BOOL usesController) {
    if (!usesController) {
        id style = info[@"UIStatusBarStyle"];
        if (!style || [style isEqual:@"UIStatusBarStyleDefault"]) return @"automatic";
        if ([style isEqual:@"UIStatusBarStyleLightContent"]) return @"light";
        if ([style isEqual:@"UIStatusBarStyleDarkContent"]) return @"dark";
        return nil;
    }
    @try {
        UIViewController *owner = statusOwner(root, YES);
        if (!owner) return nil;
        switch (owner.preferredStatusBarStyle) {
            case UIStatusBarStyleDefault: return @"automatic";
            case UIStatusBarStyleLightContent: return @"light";
            case UIStatusBarStyleDarkContent: return @"dark";
            default: return nil;
        }
    } @catch (NSException *exception) {
        // A failing app preference must not discard a valid measurement.
        return nil;
    }
}

// A controller can query its own scene's manager while deciding either
// preference. A nested read uses UIKit's original answer. Only the visual
// snapshot requests a style, never an app's frame or visibility query.
static BOOL resolveStatus(UIWindowScene *scene, CGRect *frame, NSString **style) {
    static BOOL resolving;
    if (!NSThread.isMainThread || resolving || !scene ||
        ![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return NO;
    resolving = YES;
    @try {
        UIWindow *window = scene.keyWindow;
        if (!window || window.hidden || !window.rootViewController) {
            for (UIWindow *candidate in scene.windows) {
                if (candidate.windowLevel == UIWindowLevelNormal && candidate.rootViewController &&
                    !candidate.hidden && candidate.alpha > 0) {
                    window = candidate;
                    break;
                }
            }
        }
        if (!window || window.hidden || !window.rootViewController) return NO;
        *frame = CGRectZero;
        if (phLand && appsim_profile_idiom() == UIUserInterfaceIdiomPhone) return YES;
        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        NSNumber *controlled = info[@"UIViewControllerBasedStatusBarAppearance"];
        BOOL usesController = !controlled || controlled.boolValue;
        if (!usesController) {
            if ([info[@"UIStatusBarHidden"] boolValue]) return YES;
        } else {
            UIViewController *controller = statusOwner(window.rootViewController, NO);
            if (!controller) return NO;
            if (controller.prefersStatusBarHidden) return YES;
        }
        CGFloat width = window.bounds.size.width;
        CGFloat height = window.safeAreaInsets.top;
        if (width <= 0 || height <= 0) return NO;
        *frame = CGRectMake(0, 0, width, height);
        if (style) *style = statusStyle(window.rootViewController, info, usesController);
        return YES;
    } @finally {
        resolving = NO;
    }
}

// Some bridges ask the status manager for a measurement from a module
// queue. Publish an immutable snapshot per manager on main. A background
// caller never walks UIKit or waits on a synchronous dispatch to main.
static char measurementKey;

static BOOL measureStatus(UIWindowScene *scene, CGRect *frame, NSString **style) {
    if (!NSThread.isMainThread) return NO;
    UIStatusBarManager *manager = scene.statusBarManager;
    if (!manager || !originalFrame || !originalHidden || !resolveStatus(scene, frame, style)) return NO;
    NSValue *previous = objc_getAssociatedObject(manager, &measurementKey);
    if (!previous || !CGRectEqualToRect(previous.CGRectValue, *frame)) {
        objc_setAssociatedObject(manager, &measurementKey, [NSValue valueWithCGRect:*frame],
                                 OBJC_ASSOCIATION_RETAIN);
    }
    return YES;
}

static BOOL statusForManager(UIStatusBarManager *manager, CGRect *frame) {
    if (!NSThread.isMainThread) {
        NSValue *cached = objc_getAssociatedObject(manager, &measurementKey);
        if (!cached) return NO;
        *frame = cached.CGRectValue;
        return YES;
    }
    for (UIScene *item in UIApplication.sharedApplication.connectedScenes) {
        if (![item isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)item;
        if (scene.statusBarManager == manager) return measureStatus(scene, frame, NULL);
    }
    return NO;
}

static CGRect statusFrame(UIStatusBarManager *manager, SEL selector) {
    CGRect frame;
    if (appCaller(__builtin_return_address(0)) && statusForManager(manager, &frame)) return frame;
    return ((CGRect (*)(id, SEL))originalFrame)(manager, selector);
}

static BOOL statusHidden(UIStatusBarManager *manager, SEL selector) {
    CGRect frame;
    if (appCaller(__builtin_return_address(0)) && statusForManager(manager, &frame))
        return CGRectIsEmpty(frame);
    return ((BOOL (*)(id, SEL))originalHidden)(manager, selector);
}

static CGFloat statusHeight(UIWindow *window, NSString **style) {
    UIWindowScene *scene = window.windowScene;
    CGRect frame;
    if (measureStatus(scene, &frame, style)) return frame.size.height;
    return scene.statusBarManager.statusBarFrame.size.height;
}

// Compare the complete type. CGRect's encoding can exceed a fixed buffer.
static Method typedGetter(Class type, SEL selector, const char *encoding) {
    Method method = class_getInstanceMethod(type, selector);
    if (!method || method_getNumberOfArguments(method) != 2) return NULL;
    char *result = method_copyReturnType(method);
    BOOL matches = result && !strcmp(result, encoding);
    free(result);
    return matches ? method : NULL;
}

// Avoid replacing a superclass implementation or calling an unexpected ABI.
static void replaceGetter(Class type, SEL selector, const char *encoding, IMP replacement, IMP *old) {
    Method method = typedGetter(type, selector, encoding);
    if (!method) return;
    *old = method_getImplementation(method);
    class_replaceMethod(type, selector, replacement, method_getTypeEncoding(method));
}

static BOOL isSwiftUIHost(id object) {
    return object && [[NSBundle bundleForClass:[object class]].bundleIdentifier
                      isEqualToString:@"com.apple.SwiftUI"];
}

// Keep these SwiftUI children on phone traits while the root resolves
// its initial styles. A late idiom change can reset a slider's value or
// cause a second list layout that rounds fractional row positions again.
// Main-thread only. More than one hosting window may start in one turn.
static NSUInteger startingHosts;
static NSHashTable<UIView *> *startingViews;

static void keepPhoneTraits(Class type) {
    SEL selector = @selector(didMoveToSuperview);
    Method method = presentationMethod(type, selector, "v");
    if (!method || ![type isSubclassOfClass:UIView.class]) return;
    void (*original)(id, SEL) = (void *)method_getImplementation(method);
    presentationHook(type, selector, "v", ^(UIView *view) {
        if (startingHosts && [view isMemberOfClass:type] &&
            isSwiftUIHost(view.superview) &&
            view.traitCollection.userInterfaceIdiom == UIUserInterfaceIdiomPad &&
            ![view.traitOverrides containsTrait:UITraitUserInterfaceIdiom.class]) {
            [startingViews addObject:view];
            view.traitOverrides.userInterfaceIdiom = UIUserInterfaceIdiomPhone;
        }
        original(view, selector);
    });
}

static void beginHostedPass(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keepPhoneTraits(UISlider.class);
        keepPhoneTraits(NSClassFromString(@"SwiftUI.UpdateCoalescingCollectionView"));
    });
    if (!startingHosts) startingViews = [NSHashTable weakObjectsHashTable];
    startingHosts++;
}

static void endHostedPass(void) {
    startingHosts--;
    if (startingHosts) return;
    NSHashTable<UIView *> *views = startingViews;
    startingViews = nil;
    for (UIView *view in views) {
        id<UITraitOverrides> traits = view.traitOverrides;
        if ([traits containsTrait:UITraitUserInterfaceIdiom.class] &&
            traits.userInterfaceIdiom == UIUserInterfaceIdiomPhone)
            [traits removeTrait:UITraitUserInterfaceIdiom.class];
    }
}

// On the Catalyst host, resolving SwiftUI's Stepper style under phone
// traits can crash the Swift runtime, even in a form opened much later.
// Limit the workaround to the hosting controller's first render pass.
// The scene, window, device and later trait updates keep their phone idiom.
static void initializeHostedControls(UIWindowScene *scene) {
    if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return;
    for (UIWindow *window in scene.windows) {
        UIViewController *host = window.rootViewController;
        if (!host || window.windowLevel != UIWindowLevelNormal ||
            (!isSwiftUIHost(scene.delegate) && !isSwiftUIHost(host))) continue;
        id<UITraitOverrides> traits = host.traitOverrides;
        if ([traits containsTrait:UITraitUserInterfaceIdiom.class]) continue;
        // A TabView caches the initial native window extent. Match the
        // viewport before layout without moving app-sized child windows.
        CGRect frame = CGRectMake(0, 0, phLand ? phH : phW, phLand ? phW : phH);
        if (!CGRectEqualToRect(window.frame, frame) &&
            CGRectEqualToRect(window.frame, scene.coordinateSpace.bounds))
            window.frame = frame;
        if (appsim_profile_idiom() != UIUserInterfaceIdiomPhone) continue;
        beginHostedPass();
        traits.userInterfaceIdiom = UIUserInterfaceIdiomPad;
        dispatch_async(dispatch_get_main_queue(), ^{
            // Leave any intervening removal or replacement by the app intact.
            if ([traits containsTrait:UITraitUserInterfaceIdiom.class] &&
                traits.userInterfaceIdiom == UIUserInterfaceIdiomPad)
                [traits removeTrait:UITraitUserInterfaceIdiom.class];
            endHostedPass();
        });
    }
}

static void applyScene(UIWindowScene *scene) {
    if (!scene || ![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return;
    UIUserInterfaceIdiom idiom = appsim_profile_idiom();
    if (scene.traitCollection.userInterfaceIdiom != idiom) {
        scene.traitOverrides.userInterfaceIdiom = idiom;
    }
    // Keep an explicitly installed toolbar and its actions intact. Suppress
    // the title and separator that would otherwise precede the navigation bar.
    UITitlebar *titlebar = scene.titlebar;
    if (titlebar && !titlebar.toolbar) {
        titlebar.titleVisibility = UITitlebarTitleVisibilityHidden;
        titlebar.separatorStyle = UITitlebarSeparatorStyleNone;
    }
    for (UIWindow *window in scene.windows) {
        if (window.traitCollection.userInterfaceIdiom != idiom) {
            window.traitOverrides.userInterfaceIdiom = idiom;
        }
    }
}

// After returning to the host's default category, UIKit can report the new
// traits while an automatically sized label still holds the preceding font.
// Only reconcile semantic system fonts with the same face, weight and style.
static BOOL sameFace(UIFont *a, UIFont *b) {
    id transform = [a.fontDescriptor objectForKey:UIFontDescriptorMatrixAttribute];
    id other = [b.fontDescriptor objectForKey:UIFontDescriptorMatrixAttribute];
    return [a.fontName isEqual:b.fontName] &&
           a.fontDescriptor.symbolicTraits == b.fontDescriptor.symbolicTraits &&
           (transform == other || [transform isEqual:other]);
}

static BOOL refreshLabel(UILabel *label, UIContentSizeCategory category, UITraitCollection *previous) {
    if (!label.adjustsFontForContentSizeCategory ||
        ![label.traitCollection.preferredContentSizeCategory isEqualToString:category]) return NO;
    UIFont *current = label.font;
    UIFontTextStyle style = [current.fontDescriptor objectForKey:UIFontDescriptorTextStyleAttribute];
    if (![style isKindOfClass:NSString.class] || !style.length) return NO;
    UIFont *target = [UIFont preferredFontForTextStyle:style compatibleWithTraitCollection:label.traitCollection];
    if (current.pointSize == target.pointSize || !sameFace(current, target)) return NO;
    UIFont *old = [UIFont preferredFontForTextStyle:style compatibleWithTraitCollection:previous];
    // Equal semantic fonts can have different internal Catalyst descriptors.
    if (current.pointSize != old.pointSize || !sameFace(current, old) ||
        [current.fontDescriptor objectForKey:UIFontDescriptorFeatureSettingsAttribute]) return NO;
    // Keep rich text and any explicit per-run styling intact.
    NSAttributedString *text = label.attributedText;
    if (text.length) {
        NSRange range;
        NSDictionary *attributes = [text attributesAtIndex:0 effectiveRange:&range];
        UIFont *font = attributes[NSFontAttributeName];
        if (range.length != text.length ||
            (font && (![font isKindOfClass:UIFont.class] || font.pointSize != current.pointSize ||
                      !sameFace(font, current)))) return NO;
    }
    label.font = target;
    return YES;
}

extern void phone_text(UIWindowScene *scene, NSString *size);

BOOL appsim_phone_set_text_size(UIWindowScene *scene, NSString *size) {
    if (!scene || !getenv("APPSIM_PHONE")) return NO;
    NSMapTable<UIWindow *, UITraitCollection *> *previous = [NSMapTable weakToStrongObjectsMapTable];
    for (UIWindow *window in scene.windows) [previous setObject:window.traitCollection forKey:window];
    phone_text(scene, size);
    // A window can receive its new category before descendant labels. Force
    // trait propagation for the entire subtree in this main-thread command,
    // before another request can supersede the previous font metrics.
    UIContentSizeCategory category = UIApplication.sharedApplication.preferredContentSizeCategory;
    for (UIWindow *window in scene.windows) {
        UITraitCollection *old = [previous objectForKey:window];
        [window updateTraitsIfNeeded];
        if (!old || ![category isEqual:window.traitCollection.preferredContentSizeCategory]) continue;
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:window];
        BOOL needsLayout = NO;
        while (queue.count) {
            UIView *view = queue.lastObject;
            [queue removeLastObject];
            if ([view isKindOfClass:UILabel.class] &&
                refreshLabel((UILabel *)view, category, old)) needsLayout = YES;
            [queue addObjectsFromArray:view.subviews];
        }
        if (needsLayout) [window layoutIfNeeded];
    }
    return YES;
}

void appsim_phone_install(void) {
    if (!getenv("APPSIM_PHONE") || !getenv("APPSIM_SOCK")) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        appsim_select_display_profile();
        configureOrientation();
        _dyld_register_func_for_remove_image(imageRemoved);
        replaceGetter(UIScreen.class, @selector(scale), @encode(CGFloat),
                      (IMP)screenScale, &originalScale);
        replaceGetter(UIScreen.class, @selector(nativeScale), @encode(CGFloat),
                      (IMP)screenScale, &originalNativeScale);
        replaceGetter(UIDevice.class, @selector(userInterfaceIdiom), @encode(UIUserInterfaceIdiom),
                      (IMP)deviceIdiom, &originalIdiom);
        Class manager = UIStatusBarManager.class;
        if (typedGetter(manager, @selector(statusBarFrame), @encode(CGRect)) &&
            typedGetter(manager, @selector(isStatusBarHidden), @encode(BOOL))) {
            replaceGetter(manager, @selector(statusBarFrame), @encode(CGRect),
                          (IMP)statusFrame, &originalFrame);
            replaceGetter(manager, @selector(isStatusBarHidden), @encode(BOOL),
                          (IMP)statusHidden, &originalHidden);
        }
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIDeviceOrientationDidChangeNotification object:nil queue:nil
                         usingBlock:^(__unused NSNotification *note) {
            if (!NSThread.isMainThread) return;
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if ([scene isKindOfClass:UIWindowScene.class]) {
                    CGRect frame;
                    measureStatus((UIWindowScene *)scene, &frame, NULL);
                }
            }
        }];
        for (NSNotificationName name in @[UISceneWillConnectNotification,
                                          UISceneDidActivateNotification,
                                          UIWindowDidBecomeKeyNotification,
                                          UIWindowDidBecomeVisibleNotification]) {
            [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                id target = note.object;
                if ([target isKindOfClass:UIWindow.class]) target = ((UIWindow *)target).windowScene;
                if ([target isKindOfClass:UIWindowScene.class]) {
                    applyScene(target);
                    if ([note.name isEqualToString:UISceneWillConnectNotification])
                        initializeHostedControls(target);
                    CGRect frame;
                    if (NSThread.isMainThread) measureStatus(target, &frame, NULL);
                }
            }];
        }
    });
}

static NSString *sizeClass(UIUserInterfaceSizeClass size) {
    switch (size) {
        case UIUserInterfaceSizeClassCompact: return @"compact";
        case UIUserInterfaceSizeClassRegular: return @"regular";
        default: return @"unspecified";
    }
}

static NSString *idiomName(UIUserInterfaceIdiom idiom) {
    switch (idiom) {
        case UIUserInterfaceIdiomPhone: return @"phone";
        case UIUserInterfaceIdiomPad: return @"pad";
        case UIUserInterfaceIdiomMac: return @"mac";
        default: return @"other";
    }
}

NSDictionary<NSString *, id> *appsim_phone_visual(UIWindow *window) {
    UITraitCollection *traits = window.traitCollection;
    UIEdgeInsets insets = window.safeAreaInsets;
    UITitlebar *bar = window.windowScene.titlebar;
    NSString *title = !bar ? @"absent" : bar.toolbar ? @"toolbar" :
        (bar.titleVisibility == UITitlebarTitleVisibilityHidden ? @"hidden" : @"visible");
    UIFont *body = [UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:traits];
    NSString *style = nil;
    CGFloat barHeight = statusHeight(window, &style);
    NSMutableDictionary *visual = [@{
        @"idiom": idiomName(traits.userInterfaceIdiom),
        @"horizontal": sizeClass(traits.horizontalSizeClass),
        @"vertical": sizeClass(traits.verticalSizeClass),
        @"safeArea": @{@"top": @(insets.top), @"left": @(insets.left),
                       @"bottom": @(insets.bottom), @"right": @(insets.right)},
        @"bodyPointSize": @(body.pointSize),
        @"titlebar": title,
        @"statusBarHeight": @(barHeight),
        @"statusBarVisible": barHeight > 0 ? @YES : @NO
    } mutableCopy];
    if (barHeight > 0 && style) visual[@"statusBarStyle"] = style;
    return visual;
}
