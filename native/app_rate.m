// Pace explicit custom drawing, not the clock that advances the app's model.
// A CADisplayLink callback may advance by a fixed step instead of measuring
// elapsed time. Dropping callbacks would stretch that animation.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <string.h>

static void (*display)(UIView *, SEL);
static void (*displayRect)(UIView *, SEL, CGRect);
static atomic_int drawingRate;
static char drawingKey;
static _Thread_local BOOL forwarding;

@interface AppsimDrawing : NSObject {
@public
    double last;
    CGRect damage;
    BOOL full;
    BOOL scheduled;
}
@end
@implementation AppsimDrawing
@end

// The main queue owns the state. Never retain a view through a pending draw.
// UIKit controls, framework views and implicit CA animations stay on their
// own schedule. The rendering implementation must belong to the staged app.
static AppsimDrawing *drawingFor(UIView *view) {
    id existing = objc_getAssociatedObject(view, &drawingKey);
    if (existing) return existing == NSNull.null ? nil : existing;
    IMP draw = class_getMethodImplementation(object_getClass(view), @selector(drawRect:));
    if (draw == class_getMethodImplementation(UIView.class, @selector(drawRect:))) return nil;
    Dl_info image;
    AppsimDrawing *state = nil;
    if (dladdr((const void *)draw, &image) && image.dli_fname && strstr(image.dli_fname, "/app.app/")) {
        state = [AppsimDrawing new];
        state->damage = CGRectNull;
    }
    objc_setAssociatedObject(view, &drawingKey, state ?: (id)NSNull.null, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return state;
}

static void flushDrawing(UIView *view, AppsimDrawing *state) {
    BOOL full = state->full;
    CGRect damage = state->damage;
    state->full = NO;
    state->damage = CGRectNull;
    state->scheduled = NO;
    state->last = CACurrentMediaTime();
    // UIKit can implement one invalidation selector in terms of the other.
    forwarding = YES;
    @try {
        if (full) display(view, @selector(setNeedsDisplay));
        else displayRect(view, @selector(setNeedsDisplayInRect:), damage);
    } @finally {
        forwarding = NO;
    }
}

static BOOL scheduleDrawing(UIView *view, BOOL full, CGRect damage) {
    int fps = atomic_load_explicit(&drawingRate, memory_order_relaxed);
    if (!fps || forwarding || !NSThread.isMainThread || !view.window) return NO;
    AppsimDrawing *state = drawingFor(view);
    if (!state) return NO;
    state->full |= full;
    if (!state->full) state->damage = CGRectUnion(state->damage, damage);
    if (state->scheduled) return YES;
    double wait = state->last + 1.0 / fps - CACurrentMediaTime();
    if (wait <= 0) {
        flushDrawing(view, state);
    } else {
        // Bound backlog to one union per view. Send the last update even
        // when the producer stops invalidating or the rate changes.
        state->scheduled = YES;
        __weak UIView *weakView = view;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ceil(wait * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView *target = weakView;
            if (target) flushDrawing(target, state);
        });
    }
    return YES;
}

static void invalidateView(UIView *view, SEL selector) {
    if (!scheduleDrawing(view, YES, CGRectNull)) display(view, selector);
}

static void invalidateRect(UIView *view, SEL selector, CGRect rect) {
    if (!scheduleDrawing(view, NO, rect)) displayRect(view, selector, rect);
}

void appsim_set_app_rate(int fps) {
    if (fps) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            Method all = class_getInstanceMethod(UIView.class, @selector(setNeedsDisplay));
            Method rect = class_getInstanceMethod(UIView.class, @selector(setNeedsDisplayInRect:));
            display = (void *)method_getImplementation(all);
            displayRect = (void *)method_getImplementation(rect);
            method_setImplementation(all, (IMP)invalidateView);
            method_setImplementation(rect, (IMP)invalidateRect);
        });
    }
    atomic_store_explicit(&drawingRate, fps, memory_order_relaxed);
}
