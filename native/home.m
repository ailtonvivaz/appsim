#import "home.h"
#import "lifecycle.h"
#import "media_capture.h"
#include <stdatomic.h>
#include <time.h>

// Only the main queue changes the presentation. The producer can wait on
// a delivered version without polling UIKit or capturing the hidden app.
static _Atomic uint64_t version;
static CGSize size;
static BOOL dark;
static UIImage *cached;
static NSString *contact;
static NSNumber *contactRevision;
static BOOL trackingIcon;
static uint64_t began, last;

uint64_t appsim_home_version(void) {
    return atomic_load(&version);
}

void appsim_home_cancel(void) {
    contact = nil;
    contactRevision = nil;
    trackingIcon = NO;
}

void appsim_home_sync(UIWindow *window) {
    static uint64_t serial;
    BOOL active = appsim_background();
    BOOL visible = appsim_home_version() != 0;
    if (!active && !visible) return;
    if (active) {
        BOOL night = window.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
        if (visible && CGSizeEqualToSize(size, window.bounds.size) && night == dark) return;
        size = window.bounds.size;
        dark = night;
    }
    cached = nil;
    appsim_home_cancel();
    atomic_store(&version, active ? ++serial : 0);
    stream_wake();
}

static NSString *text(id value) {
    if (![value isKindOfClass:NSString.class] || ![value length] || [value length] > 256 ||
        ![value canBeConvertedToEncoding:NSUTF8StringEncoding]) return nil;
    return value;
}

static NSString *displayName(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    return text([bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]) ?:
           text([bundle objectForInfoDictionaryKey:@"CFBundleName"]) ?:
           text([bundle objectForInfoDictionaryKey:@"CFBundleExecutable"]) ?: @"App";
}

static UIImage *bundleIcon(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSDictionary *info = bundle.infoDictionary;
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *key in @[@"CFBundleIcons", @"CFBundleIcons~ipad"]) {
        id icons = info[key];
        if (![icons isKindOfClass:NSDictionary.class]) continue;
        id primary = icons[@"CFBundlePrimaryIcon"];
        if (![primary isKindOfClass:NSDictionary.class]) continue;
        id files = primary[@"CFBundleIconFiles"];
        if ([files isKindOfClass:NSArray.class]) [names addObjectsFromArray:files];
        if (primary[@"CFBundleIconName"]) [names addObject:primary[@"CFBundleIconName"]];
    }
    if ([info[@"CFBundleIconFiles"] isKindOfClass:NSArray.class])
        [names addObjectsFromArray:info[@"CFBundleIconFiles"]];
    if (info[@"CFBundleIconFile"]) [names addObject:info[@"CFBundleIconFile"]];
    [names addObjectsFromArray:@[@"AppIcon", @"Icon"]];
    for (id entry in names) {
        NSString *name = text(entry);
        if (!name || [name containsString:@"/"] || [name hasPrefix:@"."]) continue;
        UIImage *icon = [UIImage imageNamed:name inBundle:bundle compatibleWithTraitCollection:nil];
        if (icon.CGImage) return icon;
        // Catalyst can skip the iPhone idiom or the 2x file on a 3x profile.
        NSString *base = name.stringByDeletingPathExtension;
        for (NSString *suffix in @[@"@3x", @"@2x", @"", @"@2x~ipad"]) {
            NSString *path = [bundle pathForResource:[base stringByAppendingString:suffix] ofType:@"png"];
            if (path && (icon = [UIImage imageWithContentsOfFile:path]).CGImage) return icon;
        }
    }
    return nil;
}

// Use exactly the same point rectangle for the bitmap, tree and both input paths.
static CGRect iconFrame(void) {
    CGFloat side = MIN(88, floor(MIN(size.width, size.height) / 4));
    return CGRectMake(floor((size.width - side) / 2), floor((size.height - side - 32) / 2), side, side);
}

static UIImage *render(double scale) {
    if (cached && cached.scale == scale) return cached;
    CGFloat w = ceil(size.width * scale), h = ceil(size.height * scale);
    if (!(w >= 1 && h >= 1 && w <= 8192 && h <= 8192 && w * h <= 16777216)) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = scale;
    format.opaque = YES;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *icon = bundleIcon();
    cached = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        CGRect bounds = {CGPointZero, size};
        UIColor *top = dark ? [UIColor colorWithRed:.075 green:.12 blue:.21 alpha:1]
                            : [UIColor colorWithRed:.85 green:.93 blue:1 alpha:1];
        UIColor *bottom = dark ? [UIColor colorWithRed:.06 green:.24 blue:.28 alpha:1]
                               : [UIColor colorWithRed:.78 green:.94 blue:.90 alpha:1];
        NSArray *colors = @[(id)top.CGColor, (id)bottom.CGColor];
        CGGradientRef gradient = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)colors, NULL);
        CGContextDrawLinearGradient(cg, gradient, CGPointZero, CGPointMake(size.width, size.height), 0);
        CGGradientRelease(gradient);
        CGRect frame = iconFrame();
        UIBezierPath *shape = [UIBezierPath bezierPathWithRoundedRect:frame cornerRadius:frame.size.width * .23];
        CGContextSaveGState(cg);
        CGContextSetShadowWithColor(cg, CGSizeMake(0, 4), 11, [UIColor colorWithWhite:0 alpha:.16].CGColor);
        [[UIColor colorWithRed:.26 green:.34 blue:.46 alpha:1] setFill];
        [shape fill];
        CGContextRestoreGState(cg);
        CGContextSaveGState(cg);
        [shape addClip];
        if (icon) {
            [icon drawInRect:frame];
        } else {
            [UIColor.whiteColor setFill];
            CGFloat unit = frame.size.width / 10;
            for (int i = 0; i < 4; ++i) {
                CGRect tile = CGRectMake(frame.origin.x + unit * (2.5 + 3 * (i % 2)),
                                         frame.origin.y + unit * (2.5 + 3 * (i / 2)), unit * 2, unit * 2);
                [[UIBezierPath bezierPathWithRoundedRect:tile cornerRadius:unit * .5] fill];
            }
        }
        CGContextRestoreGState(cg);
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.alignment = NSTextAlignmentCenter;
        style.lineBreakMode = NSLineBreakByTruncatingTail;
        CGRect label = CGRectMake(20, CGRectGetMaxY(frame) + 12, CGRectGetWidth(bounds) - 40, 24);
        [displayName() drawInRect:label withAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold],
            NSParagraphStyleAttributeName: style,
            NSForegroundColorAttributeName: dark ? UIColor.whiteColor : [UIColor colorWithWhite:.12 alpha:1]
        }];
    }];
    return cached;
}

UIImage *appsim_home_image(double scale, uint64_t expected) {
    if (!expected || expected != appsim_home_version()) return nil;
    if (NSThread.isMainThread) return render(scale);
    // The encoder receives an immutable image. A timed-out UI turn owns
    // neither the video socket nor a buffer from the compression pool.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block UIImage *image;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (expected == appsim_home_version()) image = render(scale);
        } @catch (__unused NSException *exception) {
            image = nil;
        }
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) return nil;
    return image;
}

NSDictionary *appsim_home_tree(NSDictionary *geometry, BOOL inspect, CGPoint point) {
    CGRect r = iconFrame();
    NSDictionary *button = @{@"role": @"button", @"id": @"appsim.home.app", @"label": displayName(),
                             @"frame": @[@(r.origin.x), @(r.origin.y), @(r.size.width), @(r.size.height)]};
    NSMutableDictionary *tree = [@{@"geometry": geometry, @"nodes": @[button], @"partial": @NO} mutableCopy];
    if (inspect) tree[@"hit"] = CGRectContainsPoint(r, point) ?
        @{@"kind": @"exact", @"index": @0} : @{@"kind": @"none"};
    return tree;
}

static NSDictionary *tap(BOOL activate) {
    if (activate) {
        NSDictionary *reply = appsim_lifecycle(@{@"cmd": @"app_state", @"value": @"foreground"});
        if (reply[@"error"]) return reply;
    }
    return @{@"dispatched": @YES, @"app_state": appsim_background() ? @"background" : @"foreground"};
}

NSDictionary *appsim_home_input(NSDictionary *request, NSDictionary *geometry) {
    NSString *cmd = request[@"cmd"], *identifier = request[@"pointer_id"];
    if ([cmd isEqual:@"pointer_cancel"]) {
        if ([contact isEqual:identifier]) appsim_home_cancel();
        return tap(NO);
    }
    if (!geometry) return @{@"error": @"no_surface"};
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / NSEC_PER_MSEC;
    if (now >= [request[@"deadline"] unsignedLongLongValue]) return @{@"error": @"deadline"};
    if (contact && (now - last >= 5000 || now - began >= 60000)) appsim_home_cancel();
    BOOL pointer = [cmd isEqual:@"pointer"];
    NSString *phase = request[@"phase"];
    BOOL begin = pointer && [phase isEqual:@"begin"];
    if (pointer && !begin && ![contact isEqual:identifier]) return @{@"error": @"invalid_request"};
    if (contact && (!pointer || begin)) return @{@"error": @"conflict"};
    if (![geometry[@"revision"] isEqual:request[@"revision"]] ||
        (contact && ![contactRevision isEqual:request[@"revision"]])) {
        appsim_home_cancel();
        return @{@"error": @"stale_geometry"};
    }
    if ([cmd isEqual:@"type"] || [cmd isEqual:@"key"] || [cmd isEqual:@"fill"])
        return @{@"error": @"no_focus"};
    if ([cmd isEqual:@"adjust"]) return @{@"error": @"stale_target"};
    if (!pointer && ![cmd isEqual:@"touch"] && ![cmd isEqual:@"double_tap"])
        return @{@"error": @"unsupported"};
    CGPoint point = CGPointMake([request[@"x"] doubleValue], [request[@"y"] doubleValue]);
    if (!CGRectContainsPoint((CGRect){CGPointZero, size}, point)) {
        appsim_home_cancel();
        return @{@"error": @"outside_surface"};
    }
    BOOL inside = CGRectContainsPoint(iconFrame(), point);
    if (!pointer) return tap(inside);
    if (begin) {
        contact = identifier;
        contactRevision = request[@"revision"];
        began = now;
        trackingIcon = inside;
    }
    last = now;
    trackingIcon &= inside;
    if (begin || [phase isEqual:@"move"]) return tap(NO);
    BOOL activate = trackingIcon && [phase isEqual:@"end"];
    appsim_home_cancel();
    return tap(activate);
}
