#import "window_access.h"
#import <objc/runtime.h>

extern void phone_resize(UIWindowScene *scene);
extern void scale_hook(void);

NSArray<UIWindow *> *agent_windows(void) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.hidden && window.alpha > 0 && window.bounds.size.width > 50)
                [result addObject:window];
        }
    }
    // Keep UIKit's order for equal levels, including overlays within a scene.
    [result sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return result;
}

UIWindow *agent_window(CGPoint point) {
    for (UIWindow *window in agent_windows().reverseObjectEnumerator) {
        if ([window hitTest:point withEvent:nil]) return window;
    }
    return nil;
}

void phoneSize(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) phone_resize((UIWindowScene *)scene);
    }
}

// Keep the desktop boundary local to this translation unit. UIKit owns the
// scene and AppKit supplies the backing window at runtime.
@protocol AppsimWindowButton
- (void)setHidden:(BOOL)hidden;
@end

@protocol AppsimDesktopWindow
- (id<AppsimWindowButton>)standardWindowButton:(NSInteger)button;
- (void)setTitleVisibility:(NSInteger)visibility;
- (void)setIgnoresMouseEvents:(BOOL)ignore;
- (void)setFrameOrigin:(CGPoint)origin;
@end

typedef void (*OrderWindow)(id, SEL, NSInteger, NSInteger);
static OrderWindow previousOrder;
static char positioned;
static const CGPoint desktopOrigin = {-20000, -20000};

typedef void (*SetDesktopFrame)(id, SEL, CGRect, BOOL);
typedef void (*AnimateDesktopFrame)(id, SEL, CGRect, BOOL, BOOL);
static SetDesktopFrame previousFrame;
static AnimateDesktopFrame previousAnimatedFrame;

// AppKit can restore a frame after the first ordering, including after a
// page sheet leaves. Preserve the requested size for rotation and layout,
// but keep the desktop origin independent of the phone's coordinates.
static CGRect backingFrame(id window, CGRect frame) {
    if (objc_getAssociatedObject(window, &positioned)) frame.origin = desktopOrigin;
    return frame;
}

static void setDesktopFrame(id window, SEL selector, CGRect frame, BOOL display) {
    previousFrame(window, selector, backingFrame(window, frame), display);
}

static void animateDesktopFrame(id window, SEL selector, CGRect frame, BOOL display, BOOL animate) {
    previousAnimatedFrame(window, selector, backingFrame(window, frame), display, animate);
}

static void orderWindow(id<AppsimDesktopWindow> window, SEL selector,
                        NSInteger mode, NSInteger relativeTo) {
    // A transparent or ordered-out window can stop producing frames. Move
    // the backing window offscreen before its first visible ordering.
    if (mode != 0 && !objc_getAssociatedObject(window, &positioned)) {
        objc_setAssociatedObject(window, &positioned, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        for (NSInteger index = 0; index < 3; ++index)
            [[window standardWindowButton:index] setHidden:YES];
        [window setTitleVisibility:1];
        // The viewer translates pointer gestures into control requests.
        // The backing window must never deliver the same interaction again.
        [window setIgnoresMouseEvents:YES];
        [window setFrameOrigin:desktopOrigin];
    }
    previousOrder(window, selector, mode, relativeTo);
}

// AppKit would otherwise constrain the offscreen frame to a desktop display.
static CGRect keepFrame(id window, __unused SEL selector, CGRect frame, __unused id screen) {
    return backingFrame(window, frame);
}

static void ignoreActivation(__unused id application, __unused SEL selector) {}
static void ignoreForcedActivation(__unused id app, __unused SEL selector, __unused BOOL force) {}

void hookWindow(void) {
    // Scaling has its own readiness check. Retry on every scene notification,
    // even after the ordering hook has been installed.
    scale_hook();
    if (previousOrder) return;
    Class window = NSClassFromString(@"NSWindow");
    if (!window) return;
    Method order = class_getInstanceMethod(window, sel_registerName("orderWindow:relativeTo:"));
    if (!order) return;
    previousOrder = (OrderWindow)method_getImplementation(order);
    method_setImplementation(order, (IMP)orderWindow);

    Method frame = class_getInstanceMethod(window, sel_registerName("setFrame:display:"));
    if (frame) {
        previousFrame = (SetDesktopFrame)method_getImplementation(frame);
        method_setImplementation(frame, (IMP)setDesktopFrame);
    }
    Method animated = class_getInstanceMethod(window, sel_registerName("setFrame:display:animate:"));
    if (animated) {
        previousAnimatedFrame = (AnimateDesktopFrame)method_getImplementation(animated);
        method_setImplementation(animated, (IMP)animateDesktopFrame);
    }
    Method constrain = class_getInstanceMethod(window, sel_registerName("constrainFrameRect:toScreen:"));
    if (constrain) method_setImplementation(constrain, (IMP)keepFrame);
    Class app = NSClassFromString(@"NSApplication");
    Method force = class_getInstanceMethod(app, sel_registerName("activateIgnoringOtherApps:"));
    if (force) method_setImplementation(force, (IMP)ignoreForcedActivation);
    Method activate = class_getInstanceMethod(app, sel_registerName("activate"));
    if (activate) method_setImplementation(activate, (IMP)ignoreActivation);
}
