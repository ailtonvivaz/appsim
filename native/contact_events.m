// Derived from Runtime/touch.m in simless (https://github.com/abacusai/simless,
// b930130), Apache-2.0, Copyright 2026 Abacus.AI, Inc. See NOTICE.
// Modified to deliver up to five contacts in one UIKit event, preserve
// contact identity across frames and release HID objects on failure.
#import <UIKit/UIKit.h>
#import "text_selection.h"
#include <mach/mach_time.h>

// The digitizer and UIKit entry points are local to this adapter.
typedef struct __IOHIDEvent *IOHIDEventRef;
extern IOHIDEventRef IOHIDEventCreateDigitizerEvent(
    CFAllocatorRef allocator, uint64_t timestamp, uint32_t transducer, uint32_t index,
    uint32_t identity, uint32_t mask, uint32_t buttons, CGFloat x, CGFloat y, CGFloat z,
    CGFloat pressure, CGFloat barrelPressure, Boolean inRange, Boolean touching, uint32_t options);
extern IOHIDEventRef IOHIDEventCreateDigitizerFingerEventWithQuality(
    CFAllocatorRef allocator, uint64_t timestamp, uint32_t index, uint32_t identity,
    uint32_t mask, CGFloat x, CGFloat y, CGFloat z, CGFloat pressure, CGFloat twist,
    CGFloat majorRadius, CGFloat minorRadius, CGFloat quality, CGFloat density,
    CGFloat irregularity, Boolean inRange, Boolean touching, uint32_t options);
extern void IOHIDEventAppendEvent(IOHIDEventRef parent, IOHIDEventRef child, uint32_t options);
extern void IOHIDEventSetIntegerValue(IOHIDEventRef event, uint32_t field, int64_t value);

enum {
    MaxContacts = 5,
    HandTransducer = 3,
    RangeAndTouchMask = 3,
    PositionMask = 4,
    DisplayIntegratedField = (11 << 16) | 25,
};

@interface UITouch (AppsimContact)
- (void)setWindow:(UIWindow *)window;
- (void)setView:(UIView *)view;
- (void)setGestureView:(UIView *)view;
- (void)setTapCount:(NSUInteger)count;
- (void)setIsTap:(BOOL)tap;
- (void)setTimestamp:(NSTimeInterval)timestamp;
- (void)setPhase:(UITouchPhase)phase;
- (void)_setLocationInWindow:(CGPoint)point resetPrevious:(BOOL)reset;
- (void)_setIsFirstTouchForView:(BOOL)first;
- (void)_setHidEvent:(IOHIDEventRef)event;
@end

@interface UIEvent (AppsimContact)
- (void)_clearTouches;
- (void)_addTouch:(UITouch *)touch forDelayedDelivery:(BOOL)delayed;
- (void)_setHIDEvent:(IOHIDEventRef)event;
- (void)_setTimestamp:(NSTimeInterval)timestamp;
- (void)_addGestureRecognizersFromContainer:(id)container toTouch:(UITouch *)touch;
@end

@interface UIApplication (AppsimContact)
- (UIEvent *)_touchesEvent;
@end

@interface UIView (AppsimContact)
- (id)_hitTestWithContext:(id)context;
@end

@interface NSObject (AppsimHitTestContext)
- (instancetype)initWithPoint:(CGPoint)point radius:(CGFloat)radius event:(UIEvent *)event;
@end

static BOOL canScroll(UIView *view, CGVector direction) {
    for (; view; view = view.superview) {
        if (![view isKindOfClass:UIScrollView.class]) continue;
        UIScrollView *scroll = (UIScrollView *)view;
        if (!scroll.scrollEnabled) continue;
        UIEdgeInsets inset = scroll.adjustedContentInset;
        CGSize content = scroll.contentSize;
        CGSize bounds = scroll.bounds.size;
        if (direction.dx && content.width + inset.left + inset.right > bounds.width + 0.5)
            return YES;
        if (direction.dy && content.height + inset.top + inset.bottom > bounds.height + 0.5)
            return YES;
    }
    return NO;
}

// A declarative control can own recognizers without an intervening UIView.
// Preserve a scroll view's own gesture when it can move along the drag.
static void attachRecognizers(UIEvent *event, UITouch *touch, CGVector direction) {
    if ((direction.dx || direction.dy) && canScroll(touch.view, direction)) return;
    Class contextClass = NSClassFromString(@"_UIHitTestContext");
    if (![contextClass instancesRespondToSelector:@selector(initWithPoint:radius:event:)] ||
        ![event respondsToSelector:@selector(_addGestureRecognizersFromContainer:toTouch:)]) return;
    // UIKit resolves this context in window coordinates. Passing a point
    // relative to each host applies the scroll or container offset twice.
    CGPoint point = [touch locationInView:touch.window];
    for (UIView *view = touch.view; view; view = view.superview) {
        if (![view respondsToSelector:@selector(_hitTestWithContext:)]) continue;
        id context = [[contextClass alloc] initWithPoint:point radius:0 event:event];
        id hit = [view _hitTestWithContext:context];
        if (!hit) continue;
        if (![hit isKindOfClass:UIView.class])
            [event _addGestureRecognizersFromContainer:hit toTouch:touch];
        break;
    }
}

// A UIKit text recognizer can wait for another tap with zero contacts.
// It never sees a touch outside its hit path. End that sequence if a
// different target intervenes, preserving repeated taps on the same editor.
static void beginTextSequence(UIView *view) {
    appsim_forget_selection();
    static __weak UIView *previousEditor;
    UIView *editor = view;
    while (editor && ![editor isKindOfClass:UITextField.class] &&
           ![editor isKindOfClass:UITextView.class]) editor = editor.superview;
    UIView *previous = previousEditor;
    previousEditor = editor;
    if (!previous || previous == editor) return;
    Class multi = NSClassFromString(@"UITextMultiTapRecognizer");
    if (!multi) return;
    for (UIGestureRecognizer *gesture in previous.gestureRecognizers) {
        if (gesture.class != multi || !gesture.enabled || gesture.numberOfTouches) continue;
        if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
            gesture.enabled = NO;
            gesture.enabled = YES;
        }
    }
}

static NSArray<UITouch *> *beginContacts(UIWindow *window, const CGPoint *points,
                                         int count, int taps) {
    NSMutableArray<UITouch *> *contacts = [NSMutableArray arrayWithCapacity:count];
    for (int i = 0; i < count; ++i) {
        UITouch *touch = [UITouch new];
        UIView *view = [window hitTest:points[i] withEvent:nil] ?: window;
        [touch setWindow:window];
        [touch setView:view];
        if ([touch respondsToSelector:@selector(setGestureView:)]) [touch setGestureView:view];
        [touch setTapCount:taps];
        [touch _setLocationInWindow:points[i] resetPrevious:YES];
        if ([touch respondsToSelector:@selector(_setIsFirstTouchForView:)])
            [touch _setIsFirstTouchForView:i == 0];
        if ([touch respondsToSelector:@selector(setIsTap:)]) [touch setIsTap:YES];
        [contacts addObject:touch];
    }
    return contacts;
}

static NSArray<UITouch *> *contacts;
static __weak UIView *singleTarget;

// A pan can cancel the original view's delivery and clear touch.view while
// the recognizer still owns this exact touch. Keep the initial target weak.
BOOL appsim_contact_drives_pan(UIWindow *window, UIView *target, UIView *owner) {
    if (contacts.count != 1 || !target || singleTarget != target) return NO;
    UITouch *touch = contacts.firstObject;
    if (touch.window != window || touch.phase != UITouchPhaseMoved ||
        (touch.view && touch.view != target)) return NO;
    for (UIGestureRecognizer *gesture in touch.gestureRecognizers) {
        if (gesture.view == owner && [gesture isKindOfClass:UIPanGestureRecognizer.class] &&
            gesture.enabled && gesture.numberOfTouches == 1 &&
            (gesture.state == UIGestureRecognizerStateBegan ||
             gesture.state == UIGestureRecognizerStateChanged)) return YES;
    }
    return NO;
}

// The control channel dispatches on the main queue. Hit-test only at the start.
// Later frames retain the same targets and indices across view boundaries.
NSString *agent_touch(UIWindow *window, const CGPoint *points, int count,
                      UITouchPhase phase, CGVector direction, int taps) {
    static NSTimeInterval previousTime;
    if (!window || !points || count < 1 || count > MaxContacts) return @"Invalid contact batch";
    BOOL began = phase == UITouchPhaseBegan;
    BOOL down = phase != UITouchPhaseEnded && phase != UITouchPhaseCancelled;
    BOOL delivered = NO;
    IOHIDEventRef hand = NULL;
    @try {
        UIApplication *app = UIApplication.sharedApplication;
        if (![app respondsToSelector:@selector(_touchesEvent)]) return @"Touch events unavailable";
        if (began) {
            contacts = beginContacts(window, points, count, taps);
            singleTarget = count == 1 ? contacts.firstObject.view : nil;
        }
        if (contacts.count != (NSUInteger)count) return @"Missing initial contacts";

        uint64_t timestamp = mach_absolute_time();
        uint32_t mask = phase == UITouchPhaseMoved ? PositionMask : RangeAndTouchMask;
        hand = IOHIDEventCreateDigitizerEvent(NULL, timestamp, HandTransducer, 0, 0, mask,
                                             0, 0, 0, 0, 0, 0, false, down, 0);
        if (!hand) return @"Digitizer event unavailable";
        IOHIDEventSetIntegerValue(hand, DisplayIntegratedField, 1);

        // UIKit compares uptime in seconds. Two frames can share a clock tick.
        NSTimeInterval now = MAX(NSProcessInfo.processInfo.systemUptime, previousTime + 0.0005);
        previousTime = now;
        UIEvent *event = [app _touchesEvent];
        if (!event) return @"Touch event unavailable";
        [event _clearTouches];
        if ([event respondsToSelector:@selector(_setTimestamp:)]) [event _setTimestamp:now];

        for (int i = 0; i < count; ++i) {
            UITouch *touch = contacts[i];
            if (!began) {
                [touch _setLocationInWindow:points[i] resetPrevious:NO];
                if (phase == UITouchPhaseMoved && [touch respondsToSelector:@selector(setIsTap:)])
                    [touch setIsTap:NO];
            }
            [touch setPhase:phase];
            [touch setTimestamp:now];
            IOHIDEventRef finger = IOHIDEventCreateDigitizerFingerEventWithQuality(
                NULL, timestamp, i + 1, i + 2, mask, points[i].x, points[i].y,
                0, 0, 0, 5, 5, 1, 1, 1, down, down, 0);
            if (!finger) return @"Finger event unavailable";
            IOHIDEventAppendEvent(hand, finger, 0);
            CFRelease(finger);
        }

        if ([event respondsToSelector:@selector(_setHIDEvent:)]) [event _setHIDEvent:hand];
        for (UITouch *touch in contacts) {
            if ([touch respondsToSelector:@selector(_setHidEvent:)]) [touch _setHidEvent:hand];
            [event _addTouch:touch forDelayedDelivery:NO];
            if (began) attachRecognizers(event, touch, direction);
        }
        // UIKit retires the previous touch when the new event is assembled.
        // Checking numberOfTouches before that would still count a lifted finger.
        if (began) beginTextSequence(contacts.firstObject.view);
        [app sendEvent:event];
        delivered = YES;
        return nil;
    } @catch (NSException *exception) {
        return @"Touch dispatch failed";
    } @finally {
        if (hand) CFRelease(hand);
        if (!down || !delivered) {
            contacts = nil;
            singleTarget = nil;
        }
    }
}
