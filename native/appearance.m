#import "window_access.h"
#import "display_accessibility.h"
#include <stdlib.h>
#include <sys/utsname.h>

extern long phStyle;
extern void phone_text(UIWindowScene *scene, NSString *size);
extern void phone_turn(UIWindowScene *scene, BOOL landscape);
extern BOOL keyboard_up(void);

static NSUInteger keyboardShows;
static CGRect lastShownFrame;

static UIWindowScene *appearanceScene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)scene;
    }
    return nil;
}

static UIWindow *appearanceWindow(UIWindowScene *scene) {
    for (UIWindow *window in scene.windows) {
        if (window.isKeyWindow) return window;
    }
    return scene.windows.firstObject;
}

// Read live traits from the window. The simulation command combines these
// observations with the selected machine and current occlusion geometry.
NSDictionary *look_info(void) {
    UIWindowScene *scene = appearanceScene();
    UIWindow *window = appearanceWindow(scene);
    UITraitCollection *traits = window.traitCollection;
    CGSize size = window.bounds.size;
    UIEdgeInsets safe = window.safeAreaInsets;
    UIDevice *device = UIDevice.currentDevice;
    NSDictionary *settings = appsim_preferences(AppsimDisplaySettings);
    struct utsname host = {0};
    uname(&host);
    return @{
        @"size": @[@(size.width), @(size.height)],
        @"safeArea": @[@(safe.top), @(safe.left), @(safe.bottom), @(safe.right)],
        @"statusBar": @(scene.statusBarManager.statusBarFrame.size.height),
        @"style": traits.userInterfaceStyle == UIUserInterfaceStyleDark ? @"dark" : @"light",
        @"sizeClass": [NSString stringWithFormat:@"%ldx%ld", (long)traits.horizontalSizeClass,
                                                (long)traits.verticalSizeClass],
        @"scale": @(traits.displayScale),
        @"text": traits.preferredContentSizeCategory ?: UIContentSizeCategoryUnspecified,
        @"orientation": @(scene.interfaceOrientation),
        @"model": device.model,
        @"machine": @(host.machine),
        @"system": [NSString stringWithFormat:@"%@ %@", device.systemName, device.systemVersion],
        @"locale": NSLocale.currentLocale.localeIdentifier,
        @"zone": NSTimeZone.localTimeZone.name,
        @"keyboardUp": @(keyboard_up()),
        @"keyboardShown": @(keyboardShows),
        @"keyboardFrame": NSStringFromCGRect(lastShownFrame),
        @"reduceMotion": settings[@"reduce_motion"][@"enabled"],
        @"display_settings": settings,
        @"accessibility_settings": appsim_preferences(AppsimAccessibilityStatus),
    };
}

NSString *look_set(NSString *key, NSString *value) {
    UIWindowScene *scene = appearanceScene();
    if ([key isEqual:@"appearance"]) {
        UIUserInterfaceStyle style = UIUserInterfaceStyleUnspecified;
        if ([value isEqual:@"dark"]) style = UIUserInterfaceStyleDark;
        else if ([value isEqual:@"light"]) style = UIUserInterfaceStyleLight;
        // Keep future profile updates in sync with the current windows.
        phStyle = style;
        scene.traitOverrides.userInterfaceStyle = style;
        for (UIWindow *window in scene.windows) window.traitOverrides.userInterfaceStyle = style;
    } else if ([key isEqual:@"text"]) {
        phone_text(scene, value);
    } else if ([key isEqual:@"orientation"]) {
        phone_turn(scene, [value isEqual:@"landscape"]);
    } else {
        return @"unsupported";
    }
    return nil;
}

__attribute__((constructor)) static void observeAppearance(void) {
    if (!getenv("APPSIM_SOCK")) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil
                    usingBlock:^(NSNotification *event) {
        // A background host window otherwise dims system colors and materials.
        UIWindow *window = event.object;
        window.traitOverrides.activeAppearance = UIUserInterfaceActiveAppearanceActive;
    }];
    [center addObserverForName:UIKeyboardWillShowNotification object:nil queue:nil
                    usingBlock:^(NSNotification *event) {
        keyboardShows++;
        lastShownFrame = [event.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    }];
}
