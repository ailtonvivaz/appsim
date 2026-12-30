#import "media_capture.h"
#import "home.h"
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <os/lock.h>

extern NSArray<UIWindow *> *agent_windows(void);

// The host window is offscreen. Request only layers belonging to the app,
// without capturing a monitor or requesting screen recording permission.
typedef int (*RenderLayer)(mach_port_t, uint32_t, uint64_t, IOSurfaceRef,
                           int32_t, int32_t, const CATransform3D *);

static RenderLayer renderer(void) {
    static dispatch_once_t once;
    static RenderLayer render;
    dispatch_once(&once, ^{
        void *quartz = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore",
                              RTLD_LAZY | RTLD_LOCAL);
        if (quartz) render = dlsym(quartz, "CARenderServerRenderLayerWithTransform");
    });
    return render;
}

static AppsimMediaFrame read_layout(void) {
    AppsimMediaFrame layout = {0};
    @try {
        layout.homeVersion = appsim_home_version();
        if (layout.homeVersion) {
            layout.points = agent_windows().firstObject.bounds.size;
            return layout;
        }
        for (UIWindow *window in agent_windows()) {
            if (layout.count == sizeof layout.windows / sizeof layout.windows[0]) break;
            CALayer *layer = window.layer;
            id context = [layer valueForKey:@"context"];
            if (!context) continue;
            if (!layout.count) layout.points = window.bounds.size;
            layout.windows[layout.count++] = (AppsimMediaWindow){
                .context = [[context valueForKey:@"contextId"] unsignedIntValue],
                .layer = (uint64_t)(__bridge void *)layer,
                .frame = window.frame,
            };
        }
    } @catch (NSException *exception) {
        // The render server and its context accessors are OS-specific.
        return (AppsimMediaFrame){0};
    }
    return layout;
}

// Bound all allocations, including transient overlay surfaces, to the same
// dimensions accepted by the viewer. VideoToolbox needs even H.264 extents.
static BOOL pixels(CGSize points, double scale, BOOL even, size_t *width, size_t *height) {
    double w = round(points.width * scale), h = round(points.height * scale);
    if (!(w >= 1 && w <= 8192 && h >= 1 && h <= 8192)) return NO;
    *width = (size_t)w;
    *height = (size_t)h;
    if (even) {
        *width &= ~(size_t)1;
        *height &= ~(size_t)1;
    }
    return *width && *height && (*width) * (*height) <= 16777216;
}

static os_unfair_lock layout_lock = OS_UNFAIR_LOCK_INIT;
static AppsimMediaFrame latest;
static dispatch_group_t refreshing;

BOOL appsim_media_frame(AppsimMediaFrame *frame, double scale, BOOL first) {
    if (!renderer() || !(scale >= 1 && scale <= 3)) return NO;
    os_unfair_lock_lock(&layout_lock);
    if (!refreshing) {
        refreshing = dispatch_group_create();
        dispatch_group_async(refreshing, dispatch_get_main_queue(), ^{
            AppsimMediaFrame layout = read_layout();
            os_unfair_lock_lock(&layout_lock);
            latest = layout;
            refreshing = nil;
            os_unfair_lock_unlock(&layout_lock);
        });
    }
    dispatch_group_t pending = refreshing;
    BOOL changed = latest.homeVersion != appsim_home_version();
    os_unfair_lock_unlock(&layout_lock);
    if ((first || changed) && dispatch_group_wait(pending, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)))
        return NO;
    os_unfair_lock_lock(&layout_lock);
    *frame = latest;
    os_unfair_lock_unlock(&layout_lock);
    frame->scale = scale;
    return frame->homeVersion == appsim_home_version() && (frame->homeVersion || frame->count) &&
           pixels(frame->points, scale, YES, &frame->width, &frame->height);
}

static IOSurfaceRef new_surface(size_t width, size_t height) CF_RETURNS_RETAINED {
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth: @(width), (id)kIOSurfaceHeight: @(height),
        (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA)
    });
}

static CGContextRef bitmap(IOSurfaceRef surface) CF_RETURNS_RETAINED {
    static dispatch_once_t once;
    static CGColorSpaceRef rgb;
    dispatch_once(&once, ^{ rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    void *base = IOSurfaceGetBaseAddress(surface);
    if (!base || !rgb) return NULL;
    CGBitmapInfo format = (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
    return CGBitmapContextCreate(base, IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface), 8,
                                 IOSurfaceGetBytesPerRow(surface), rgb, format);
}

static BOOL clear_surface(IOSurfaceRef surface) {
    if (IOSurfaceLock(surface, 0, NULL)) return NO;
    void *base = IOSurfaceGetBaseAddress(surface);
    size_t row = IOSurfaceGetBytesPerRow(surface), height = IOSurfaceGetHeight(surface);
    BOOL valid = base && row >= IOSurfaceGetWidth(surface) * 4 && height &&
                 row <= IOSurfaceGetAllocSize(surface) / height;
    if (valid) memset(base, 0, row * height);
    return !IOSurfaceUnlock(surface, 0, NULL) && valid;
}

static CGImageRef copy_image(IOSurfaceRef surface) CF_RETURNS_RETAINED {
    if (IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL)) return NULL;
    CGContextRef context = bitmap(surface);
    CGImageRef image = context ? CGBitmapContextCreateImage(context) : NULL;
    if (context) CGContextRelease(context);
    if (IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL)) {
        if (image) CGImageRelease(image);
        return NULL;
    }
    return image;
}

static BOOL composite(IOSurfaceRef target, IOSurfaceRef overlay, CGPoint origin, double scale) {
    CGImageRef image = copy_image(overlay);
    if (!image) return NO;
    if (IOSurfaceLock(target, 0, NULL)) {
        CGImageRelease(image);
        return NO;
    }
    CGContextRef context = bitmap(target);
    BOOL ready = context != NULL;
    if (ready) {
        CGFloat width = (CGFloat)CGImageGetWidth(image), height = (CGFloat)CGImageGetHeight(image);
        // UIKit measures down from the top. This bitmap measures up from the bottom.
        CGFloat y = (CGFloat)IOSurfaceGetHeight(target) - origin.y * scale - height;
        CGContextDrawImage(context, CGRectMake(origin.x * scale, y, width, height), image);
        CGContextRelease(context);
    }
    CGImageRelease(image);
    return !IOSurfaceUnlock(target, 0, NULL) && ready;
}

BOOL appsim_media_render(const AppsimMediaFrame *frame, IOSurfaceRef destination) {
    RenderLayer render = renderer();
    if (!render || !destination || frame->homeVersion != appsim_home_version() ||
        (!frame->count && !frame->homeVersion) ||
        frame->count > sizeof frame->windows / sizeof frame->windows[0] ||
        IOSurfaceGetWidth(destination) != frame->width ||
        IOSurfaceGetHeight(destination) != frame->height ||
        IOSurfaceGetPixelFormat(destination) != kCVPixelFormatType_32BGRA) return NO;
    if (frame->homeVersion) {
        UIImage *image = appsim_home_image(frame->scale, frame->homeVersion);
        if (!image.CGImage || IOSurfaceLock(destination, 0, NULL)) return NO;
        CGContextRef context = bitmap(destination);
        if (context) {
            CGContextDrawImage(context, CGRectMake(0, 0, frame->width, frame->height), image.CGImage);
            CGContextRelease(context);
        }
        return !IOSurfaceUnlock(destination, 0, NULL) && context != NULL;
    }
    CATransform3D transform = CATransform3DMakeScale(frame->scale, frame->scale, 1);
    AppsimMediaWindow base = frame->windows[0];
    if (!clear_surface(destination) ||
        !render(0, base.context, base.layer, destination, 0, 0, &transform)) return NO;

    // Keyboards and alerts have independent layer trees. Composite back to
    // front and keep just one temporary surface alive at a time.
    for (size_t i = 1; i < frame->count; i++) {
        AppsimMediaWindow window = frame->windows[i];
        // A keyboard being dismissed may already have zero height or sit
        // entirely outside the phone while its layer tree is still present.
        CGRect bounds = {.origin = CGPointZero, .size = frame->points};
        if (CGRectIsEmpty(window.frame) || !CGRectIntersectsRect(bounds, window.frame)) continue;
        CGPoint origin = window.frame.origin;
        size_t w, h;
        if (!isfinite(origin.x) || !isfinite(origin.y) ||
            !pixels(window.frame.size, frame->scale, NO, &w, &h)) return NO;
        IOSurfaceRef overlay = new_surface(w, h);
        if (!overlay) return NO;
        BOOL ok = clear_surface(overlay);
        // A transient window can disappear between layout and rendering.
        if (ok && render(0, window.context, window.layer, overlay, 0, 0, &transform))
            ok = composite(destination, overlay, origin, frame->scale);
        CFRelease(overlay);
        if (!ok) return NO;
    }
    return YES;
}

UIImage *shot_image(double scale) {
    if (!(scale >= 1 && scale <= 3) || !renderer()) return nil;
    [CATransaction flush];
    AppsimMediaFrame frame = read_layout();
    os_unfair_lock_lock(&layout_lock);
    latest = frame;
    os_unfair_lock_unlock(&layout_lock);
    frame.scale = scale;
    if (!frame.count || !pixels(frame.points, scale, NO, &frame.width, &frame.height)) return nil;
    IOSurfaceRef surface = new_surface(frame.width, frame.height);
    if (!surface) return nil;
    CGImageRef image = appsim_media_render(&frame, surface) ? copy_image(surface) : NULL;
    CFRelease(surface);
    if (!image) return nil;
    UIImage *result = [UIImage imageWithCGImage:image scale:scale orientation:UIImageOrientationUp];
    CGImageRelease(image);
    return result;
}
