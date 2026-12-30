#import "accessibility.h"
#import "phone_keyboard.h"

#import <CommonCrypto/CommonDigest.h>
#import <WebKit/WebKit.h>
#import <objc/message.h>
#include <time.h>

// Bound work before calling a virtual container and before copying text.
// Leave room in the four MiB response for geometry and all four web views.
enum {
    MaxDepth = 90,
    MaxChildren = 4096,
    MaxObjects = 16384,
    MaxEdges = 32768,
    MaxNodes = 4096,
    MaxFieldLength = 8192,
    MaxNativeBytes = 2 * 1024 * 1024,
};

static NSString *role(NSObject *object, UIAccessibilityTraits traits) {
    if ([object isKindOfClass:UITextField.class] ||
        ([object isKindOfClass:UITextView.class] && ((UITextView *)object).editable))
        return @"textField";
    if (traits & UIAccessibilityTraitToggleButton) return @"switch";
    if (traits & UIAccessibilityTraitButton) return @"button";
    if (traits & UIAccessibilityTraitLink) return @"link";
    if (traits & UIAccessibilityTraitSearchField) return @"searchField";
    if (traits & UIAccessibilityTraitHeader) return @"header";
    if (traits & UIAccessibilityTraitImage) return @"image";
    if (traits & UIAccessibilityTraitAdjustable) return @"slider";
    if (traits & UIAccessibilityTraitStaticText) return @"text";
    return @"other";
}

static BOOL leaving(UIView *view) {
    return [view isKindOfClass:NSClassFromString(@"_UIContextMenuContainerView")] &&
           !view.userInteractionEnabled;
}

static BOOL visible(UIView *view) {
    return !view.hidden && view.alpha >= .02 && !leaving(view);
}

static BOOL usable(CGRect rect) {
    return !CGRectIsNull(rect) && !CGRectIsInfinite(rect) &&
        isfinite(rect.origin.x) && isfinite(rect.origin.y) &&
        isfinite(rect.size.width) && isfinite(rect.size.height) &&
        rect.size.width >= 0 && rect.size.height >= 0;
}

static BOOL secure(NSObject *object) {
    return ([object isKindOfClass:UITextField.class] && ((UITextField *)object).secureTextEntry) ||
           ([object isKindOfClass:UITextView.class] && ((UITextView *)object).secureTextEntry);
}

// The next observation must still describe this control. A weak owner key
// distinguishes replacement views with identical labels without keeping any
// app view alive. Virtual accessibility elements can be rebuilt on each read.
// The application never receives the token or a synthetic touch.
static NSString *adjustmentToken(UIView *owner, NSDictionary *node) {
    static NSMapTable<UIView *, NSString *> *identities;
    if (!identities) {
        identities = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory |
                                                      NSPointerFunctionsObjectPointerPersonality
                                           valueOptions:NSPointerFunctionsStrongMemory];
    }
    NSString *identity = [identities objectForKey:owner];
    if (!identity) {
        identity = NSUUID.UUID.UUIDString;
        [identities setObject:identity forKey:owner];
    }
    NSData *projection = [NSJSONSerialization dataWithJSONObject:@[identity, node]
                                                        options:NSJSONWritingSortedKeys error:nil];
    if (!projection || projection.length > UINT32_MAX) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(projection.bytes, (CC_LONG)projection.length, digest);
    static const char hex[] = "0123456789abcdef";
    char result[sizeof(digest) * 2];
    for (NSUInteger i = 0; i < sizeof(digest); i++) {
        result[i*2] = hex[digest[i] >> 4];
        result[i*2+1] = hex[digest[i] & 15];
    }
    return [[NSString alloc] initWithBytes:result length:sizeof(result) encoding:NSASCIIStringEncoding];
}

@implementation AppsimAccessibility {
    NSArray<UIWindow *> *_windows;
    NSMutableArray<NSDictionary *> *_observations;
    NSMutableArray<WKWebView *> *_views;
    NSHashTable *_seen, *_moving;
    NSMapTable<UIView *, NSValue *> *_viewports;
    uint64_t _deadline;
    NSUInteger _remaining, _edges, _viewEdges, _bytes;
    BOOL _containers, _partial, _stopped, _transitioning;
    NSArray<UIView *> *_hitPath;
    CGPoint _point;
    NSUInteger _hitDistance, _hitIndex;
    NSObject *_hitObject;
    UIView *_hitOwner;
    BOOL _direct, _ambiguous;
}

- (NSArray *)nodes { return _observations; }
- (NSArray *)webViews { return _views; }
- (BOOL)partial { return _partial; }
- (BOOL)scrolling { return _moving.count != 0; }
- (BOOL)transitioning { return _transitioning; }

// A page can expose its final accessibility frames while the previous
// controller still occupies the screen. Observe UIKit's own transition
// lifetime. Never load a view, inspect every layer animation or delay
// an otherwise idle screen by a fixed interval.
- (void)observeTransition:(UIViewController *)controller window:(UIWindow *)window {
    if (_transitioning || !controller || controller.viewIfLoaded.window != window) return;
    if (controller.transitionCoordinator.isAnimated || controller.isBeingPresented ||
        controller.isBeingDismissed || controller.presentedViewController.isBeingPresented ||
        controller.presentedViewController.isBeingDismissed) _transitioning = YES;
}

- (UIView *)receiverAt:(CGPoint)point winner:(UIWindow **)winner {
    for (UIWindow *window in _windows.reverseObjectEnumerator) {
        // The extra point query shares the traversal deadline.
        if (winner && [self expired]) break;
        UIView *hit = [window hitTest:point withEvent:nil];
        if (hit) {
            if (winner) *winner = window;
            return hit;
        }
    }
    return nil;
}

// Coverage is a center hit test. Drawing order alone does not tell whether
// a small badge, a modal surface or an ancestor receives the gesture.
- (BOOL)covered:(UIView *)view window:(UIWindow *)window center:(CGPoint)point
           node:(NSMutableDictionary *)node {
    if (!view || !CGRectContainsPoint(window.bounds, point)) return NO;
    UIView *hit = [self receiverAt:point winner:NULL];
    // The element may be a virtual proxy. Follow the actual center hit so
    // a fixed control above a scroller remains eligible for target waits.
    if (_moving.count) {
        NSUInteger depth = 0;
        for (UIView *part = hit; part; part = part.superview) {
            if (depth++ > MaxDepth || [self expired]) { _partial = YES; break; }
            if ([_moving containsObject:part]) { node[@"scrolling"] = @YES; break; }
        }
    }
    if (!hit || hit == view || [hit isDescendantOfView:view]) return NO;
    if ([view isDescendantOfView:hit]) {
        UIView *scroll = view;
        while (scroll && scroll != hit && ![scroll isKindOfClass:UIScrollView.class])
            scroll = scroll.superview;
        if (!scroll || scroll == hit) return NO;
        for (UIView *part = scroll; part && part != hit; part = part.superview)
            if (!part.userInteractionEnabled) return NO;
        return YES;
    }
    if (hit.window != window) return hit.window.windowLevel >= window.windowLevel;
    UIView *branch = view;
    while (branch.superview && ![hit isDescendantOfView:branch.superview])
        branch = branch.superview;
    UIView *parent = branch.superview;
    if (!parent || parent.bounds.size.height < window.bounds.size.height / 2) return NO;
    UIView *cover = hit;
    while (cover.superview && cover.superview != parent) cover = cover.superview;
    if (branch.layer.zPosition != cover.layer.zPosition)
        return cover.layer.zPosition > branch.layer.zPosition;
    NSArray *siblings = parent.subviews;
    return [siblings indexOfObjectIdenticalTo:cover] > [siblings indexOfObjectIdenticalTo:branch];
}

- (BOOL)expired {
    // Reserve the last few milliseconds for encoding the observation.
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000 + 8 >= _deadline;
}

// Follow only UIKit parent links. Never ask a private child of an accessible
// group for its identifier, label, value or accessibility children.
- (void)prepareHit:(CGPoint)point {
    _point = point;
    _hitDistance = NSNotFound;
    if (!isfinite(point.x) || !isfinite(point.y) || _windows.count > MaxObjects || [self expired]) {
        _partial = YES;
        return;
    }
    UIWindow *window = nil;
    UIView *view = [self receiverAt:point winner:&window];
    if (!view) return;
    NSMutableArray *path = [NSMutableArray array];
    while (view && path.count <= MaxDepth && ![self expired]) {
        [path addObject:view];
        if (view == window) {
            _hitPath = path;
            return;
        }
        view = view.superview;
    }
    _partial = YES;
}

// Only emitted leaves qualify. A virtual proxy or an accessible ancestor
// represents a group. Equally close proxies cannot be ordered by paint order.
- (void)matchHit:(NSObject *)object owner:(UIView *)owner frame:(CGRect)frame bounds:(CGRect)bounds {
    bounds.size = CGSizeMake(round(bounds.size.width), round(bounds.size.height));
    if (!CGRectContainsPoint(frame, _point) || !CGRectContainsPoint(bounds, _point)) return;
    NSUInteger distance = [_hitPath indexOfObjectIdenticalTo:owner];
    if (distance == NSNotFound || distance > _hitDistance) return;
    if (distance == _hitDistance) {
        _ambiguous = YES;
        return;
    }
    _hitDistance = distance;
    _hitIndex = _observations.count - 1;
    _hitObject = _observations.lastObject[@"adjustment"] ? object : nil;
    _hitOwner = _hitObject ? owner : nil;
    _direct = distance == 0 && object == owner;
    _ambiguous = NO;
}

- (void)finishHit {
    if ([self expired]) _partial = YES;
    if (_partial || _views.count) _hit = @{@"kind": @"partial"};
    else if (_hitDistance == NSNotFound) _hit = @{@"kind": @"none"};
    else if (_ambiguous) _hit = @{@"kind": @"ambiguous"};
    else _hit = @{@"kind": _direct ? @"exact" : @"grouped", @"index": @(_hitIndex)};
    _hitPath = nil;
}

// Accessibility containers can skip physical parents. Intersect the actual
// clipping ancestors in window coordinates, once per view per observation.
// Preserve the full reported frame so a partially exposed row can still be
// inspected at an exposed point. Rectangles do not model arbitrary masks.
- (CGRect)viewport:(UIView *)view window:(UIWindow *)window depth:(NSUInteger)depth {
    if (!view || view == window) return window.bounds;
    NSValue *cached = [_viewports objectForKey:view];
    if (cached) return cached.CGRectValue;
    if (depth > MaxDepth || _viewports.count >= MaxObjects || [self expired]) {
        _partial = YES;
        return CGRectNull;
    }
    if (!_viewports) {
        _viewports = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality
                                            valueOptions:NSPointerFunctionsStrongMemory];
    }
    CGRect region = [self viewport:view.superview window:window depth:depth+1];
    if (!CGRectIsNull(region) && view.clipsToBounds) {
        CGRect clip = [view convertRect:view.bounds toView:window];
        if (!usable(clip)) {
            _partial = YES;
            return CGRectNull;
        }
        region = CGRectIntersection(region, clip);
    }
    [_viewports setObject:[NSValue valueWithCGRect:region] forKey:view];
    return region;
}

// Offsets can stop changing before UIKit has finished decelerating. During
// that interval the next tap can stop the scroll without reaching a control.
- (void)observeScroll:(UIScrollView *)scroll {
    BOOL moving = scroll.tracking || scroll.dragging || scroll.decelerating ||
        scroll.zooming || scroll.zoomBouncing;
    if (@available(macCatalyst 17.4, *))
        moving = moving || scroll.scrollAnimating || scroll.zoomAnimating;
    UIWindow *window = scroll.window;
    if (!moving || !window) return;
    CGRect region = [scroll convertRect:scroll.bounds toView:window];
    CGRect viewport = [self viewport:scroll.superview window:window depth:0];
    if (!usable(region) || !CGRectIntersectsRect(region, viewport)) return;
    if (!_moving) _moving = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    [_moving addObject:scroll];
}

- (void)collectSurfaces:(UIView *)view depth:(NSUInteger)depth {
    if (!_viewEdges || depth > MaxDepth || [self expired]) {
        _partial = YES;
        return;
    }
    _viewEdges--;
    if (!visible(view) || view.accessibilityElementsHidden) return;
    if (!_transitioning) {
        UIResponder *responder = view.nextResponder;
        if ([responder isKindOfClass:UIViewController.class])
            [self observeTransition:(UIViewController *)responder window:view.window];
    }
    if ([view isKindOfClass:UIScrollView.class]) [self observeScroll:(UIScrollView *)view];
    if ([view isKindOfClass:WKWebView.class]) {
        [_views addObject:(WKWebView *)view];
        return;
    }
    for (UIView *child in view.subviews) {
        if (!_viewEdges || [self expired]) { _partial = YES; break; }
        [self collectSurfaces:child depth:depth+1];
    }
}

- (NSString *)field:(id)value {
    if (!value) return nil;
    if (![value isKindOfClass:NSString.class] || [value length] > MaxFieldLength) {
        _partial = YES;
        return nil;
    }
    return [value length] ? [value copy] : nil;
}

- (void)record:(NSObject *)object owner:(UIView *)owner window:(UIWindow *)window
        origin:(CGPoint)origin container:(BOOL)container {
    NSString *identifier = nil;
    if (container) {
        if (![object respondsToSelector:@selector(accessibilityIdentifier)]) return;
        identifier = [self field:[(id)object accessibilityIdentifier]];
        if (!identifier) return;
    }
    CGRect frame = object.accessibilityFrame;
    if (container && [object isKindOfClass:UIView.class] && (!usable(frame) || CGRectIsEmpty(frame))) {
        UIView *view = (UIView *)object;
        frame = [view convertRect:view.bounds toView:window];
    } else {
        frame = CGRectOffset(frame, -origin.x, -origin.y);
    }
    if (!usable(frame)) {
        _partial = YES;
        return;
    }
    if (container && CGRectIsEmpty(frame)) return;

    UIAccessibilityTraits traits = 0;
    NSString *label = nil, *value = nil;
    BOOL secret = NO;
    if (!container) {
        traits = object.accessibilityTraits;
        secret = secure(object) || secure(owner);
        // Some declarative elements populate their label lazily.
        label = [self field:object.accessibilityLabel];
        if (!label && !secret) {
            SEL selector = sel_registerName("automationElements");
            if ([object respondsToSelector:selector]) {
                ((id (*)(id, SEL))objc_msgSend)(object, selector);
                label = [self field:object.accessibilityLabel];
            }
        }
        if ([object respondsToSelector:@selector(accessibilityIdentifier)])
            identifier = [self field:[(id)object accessibilityIdentifier]];
        if (!secret) value = [self field:object.accessibilityValue];
    }
    // JSON can spend six bytes per UTF-16 unit when escaping a string.
    NSUInteger cost = 384 + 6 * (label.length + value.length + identifier.length);
    if (cost > _bytes || _observations.count >= MaxNodes) {
        _partial = _stopped = YES;
        return;
    }
    _bytes -= cost;
    CGRect bounds = CGRectMake(round(frame.origin.x), round(frame.origin.y),
                               frame.size.width, frame.size.height);
    NSMutableDictionary *node = [@{
        @"role": container ? @"container" : role(object, traits),
        @"frame": @[@(bounds.origin.x), @(bounds.origin.y),
                    @(round(bounds.size.width)), @(round(bounds.size.height))]
    } mutableCopy];
    if (identifier) node[@"id"] = identifier;
    if (label) node[@"label"] = label;
    if (value) node[@"value"] = value;
    if (secret) node[@"secure"] = @YES;
    if (traits & UIAccessibilityTraitNotEnabled) node[@"disabled"] = @YES;
    if (traits & UIAccessibilityTraitSelected) node[@"selected"] = @YES;
    UIView *ancestor = owner == object ? owner.superview : owner;
    CGRect viewport = [self viewport:ancestor window:window depth:0];
    CGPoint center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    if (!CGRectIntersectsRect(bounds, viewport)) node[@"offscreen"] = @YES;
    else if (!container && (!CGRectContainsPoint(viewport, center) ||
                             [self covered:owner window:window center:center node:node]))
        node[@"covered"] = @YES;
    if ([node[@"role"] isEqual:@"slider"] && !secret &&
        !node[@"disabled"] && !node[@"covered"] && !node[@"offscreen"] && !node[@"scrolling"] &&
        round(bounds.size.width) > 0 && round(bounds.size.height) > 0 &&
        (![owner isKindOfClass:UIControl.class] || ((UIControl *)owner).enabled) &&
        [object respondsToSelector:@selector(accessibilityIncrement)] &&
        [object respondsToSelector:@selector(accessibilityDecrement)]) {
        node[@"adjustment"] = adjustmentToken(owner, node);
    }
    [_observations addObject:node];
    // A node covered at its center can still receive a hit at this point.
    if (!container && _hitPath.lastObject == window && !node[@"offscreen"] &&
        CGRectContainsPoint(viewport, _point))
        [self matchHit:object owner:owner frame:frame bounds:bounds];
}

- (NSObject *)adjustableTarget:(NSString *)token inWindows:(NSArray<UIWindow *> *)windows {
    if (!NSThread.isMainThread || !_hitObject || self.partial || self.scrolling ||
        self.transitioning || _views.count || _ambiguous || [self expired] ||
        ![_observations[_hitIndex][@"adjustment"] isEqual:token]) return nil;
    for (NSUInteger i = 0; i < _observations.count; i++) {
        if (i != _hitIndex && [_observations[i][@"adjustment"] isEqual:token]) return nil;
    }

    // An app getter later in the walk may have hidden or replaced a view,
    // opened a different window, moved the element or changed its value.
    UIWindow *window = _hitOwner.window;
    if (!window || ![windows containsObject:window] || !_hitObject.isAccessibilityElement ||
        _hitObject.accessibilityElementsHidden) return nil;
    NSUInteger depth = 0;
    for (UIView *part = _hitOwner; part; part = part.superview) {
        if (depth++ > MaxDepth || !visible(part) || part.accessibilityElementsHidden ||
            [self expired]) return nil;
    }
    AppsimAccessibility *probe = [AppsimAccessibility new];
    probe->_windows = windows;
    probe->_deadline = _deadline;
    probe->_bytes = MaxNativeBytes;
    probe->_observations = [NSMutableArray array];
    [probe prepareHit:_point];
    [probe record:_hitObject owner:_hitOwner window:window
           origin:window.accessibilityFrame.origin container:NO];
    [probe finishHit];
    if (probe.partial || probe->_hitObject != _hitObject ||
        ![probe.nodes.firstObject[@"adjustment"] isEqual:token]) return nil;
    return _hitObject;
}

// Reserve the edges before descending. This also bounds wide graphs with
// repeated references, nil entries, cycles or an inflated element count.
- (NSUInteger)reserve:(NSUInteger)count {
    NSUInteger take = MIN(count, MIN((NSUInteger)MaxChildren, _edges));
    if (take < count) _partial = YES;
    _edges -= take;
    return take;
}

- (NSArray *)children:(NSObject *)object view:(UIView *)view {
    NSArray *explicit = object.accessibilityElements;
    if (explicit.count) {
        NSUInteger n = [self reserve:explicit.count];
        return [explicit subarrayWithRange:NSMakeRange(0, n)];
    }
    NSInteger size = object.accessibilityElementCount;
    if (size > 0 && size != NSNotFound) {
        NSUInteger count = [self reserve:(NSUInteger)size];
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger index = 0; index < count; index++) {
            if ([self expired]) { _partial = _stopped = YES; break; }
            id child = [object accessibilityElementAtIndex:(NSInteger)index];
            if (child) [items addObject:child];
        }
        if (items.count || size > (NSInteger)count) return items;
    }
    // SwiftUI can intentionally expose an empty accessibility subtree.
    // Walking its private drawing views would bypass that decision.
    if (!view || [NSStringFromClass(view.class) containsString:@"_UIHostingView"]) return @[];
    NSArray *children = view.subviews;
    return [children subarrayWithRange:NSMakeRange(0, [self reserve:children.count])];
}

- (void)visit:(NSObject *)object owner:(UIView *)owner window:(UIWindow *)window
       origin:(CGPoint)origin depth:(NSUInteger)depth {
    if (!object || _stopped || [_seen containsObject:object]) return;
    if (depth > MaxDepth) { _partial = YES; return; }
    if (!_remaining || [self expired]) { _partial = _stopped = YES; return; }
    _remaining--;
    [_seen addObject:object];
    UIView *view = [object isKindOfClass:UIView.class] ? (UIView *)object : nil;
    if (view) {
        if (!visible(view) || [view isKindOfClass:WKWebView.class]) return;
        owner = view;
    }
    if (object.accessibilityElementsHidden) return;
    BOOL leaf = object.isAccessibilityElement;
    if (leaf || _containers)
        [self record:object owner:owner window:window origin:origin container:!leaf];
    if (leaf || _stopped) return;

    NSArray *children = [self children:object view:view];
    // A visible modal surface owns its siblings' accessibility focus.
    for (id child in children.reverseObjectEnumerator) {
        if (![child isKindOfClass:UIView.class]) continue;
        UIView *candidate = child;
        if (candidate.accessibilityViewIsModal && visible(candidate) &&
            ![candidate isKindOfClass:NSClassFromString(@"UIDimmingView")]) {
            [self visit:child owner:owner window:window origin:origin depth:depth+1];
            return;
        }
    }
    for (id child in children) {
        if (_stopped) break;
        @autoreleasepool {
            [self visit:child owner:owner window:window origin:origin depth:depth+1];
        }
    }
}

+ (instancetype)readWindows:(NSArray<UIWindow *> *)windows
                 containers:(BOOL)containers
                   deadline:(uint64_t)deadline
                   hitPoint:(const CGPoint *)point {
    AppsimAccessibility *reader = [self new];
    reader->_windows = windows;
    reader->_containers = containers;
    reader->_deadline = deadline;
    reader->_remaining = reader->_viewEdges = MaxObjects;
    reader->_edges = MaxEdges;
    reader->_bytes = MaxNativeBytes;
    reader->_observations = [NSMutableArray array];
    reader->_views = [NSMutableArray array];
    reader->_seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    if (point) [reader prepareHit:*point];
    for (UIWindow *window in windows) {
        [reader observeTransition:window.rootViewController window:window];
        [reader collectSurfaces:window depth:0];
        [reader visit:window owner:window window:window origin:window.accessibilityFrame.origin depth:0];
        if (reader->_stopped) break;

        // A modal can own the window's entire accessibility list while its
        // editor still uses a keyboard above it. Only add the actual overlay,
        // never app siblings that share its role, identifier or appearance.
        UIView *keyboard = appsim_keyboard_overlay(window);
        if (keyboard && ![reader->_seen containsObject:keyboard] &&
            visible(window) && !window.accessibilityElementsHidden && visible(keyboard)) {
            UIView *hit = [reader receiverAt:keyboard.center winner:NULL];
            if (hit == keyboard || [hit isDescendantOfView:keyboard])
                [reader visit:keyboard owner:keyboard window:window
                       origin:window.accessibilityFrame.origin depth:1];
        }
        if (reader->_stopped) break;
    }
    if (point) [reader finishHit];
    reader->_windows = nil;
    reader->_seen = nil;
    reader->_viewports = nil;
    return reader;
}

+ (instancetype)readWindows:(NSArray<UIWindow *> *)windows
                 containers:(BOOL)containers
                   deadline:(uint64_t)deadline {
    return [self readWindows:windows containers:containers deadline:deadline hitPoint:NULL];
}

+ (instancetype)readWindows:(NSArray<UIWindow *> *)windows
                 containers:(BOOL)containers
                   deadline:(uint64_t)deadline
                      point:(CGPoint)point {
    return [self readWindows:windows containers:containers deadline:deadline hitPoint:&point];
}
@end
