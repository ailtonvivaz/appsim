#import "interaction.h"
#import "home.h"
#import "lifecycle.h"
#import "phone_keyboard.h"
#import "text_selection.h"
#import <UIKit/UIKit.h>
#include <math.h>
#include <time.h>

extern NSArray<UIWindow *> *agent_windows(void);
extern UIWindow *agent_window(CGPoint point);
extern BOOL appsim_contact_drives_pan(UIWindow *window, UIView *target, UIView *owner);
extern NSString *agent_touch(UIWindow *window, const CGPoint *points, int count,
                             UITouchPhase phase, CGVector direction, int taps);

static uint64_t continuous_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / NSEC_PER_MSEC;
}

static id<UIKeyInput> focused_input(void) {
    for (UIWindow *window in agent_windows().reverseObjectEnumerator) {
        id responder = nil;
        @try {
            responder = [window valueForKey:@"firstResponder"];
        } @catch (NSException *exception) {
            continue;
        }
        if (!responder || responder == window) continue;
        if (![responder conformsToProtocol:@protocol(UIKeyInput)] ||
            ![responder isKindOfClass:UIResponder.class] || ![responder isFirstResponder]) return nil;
        if ([responder isKindOfClass:UITextView.class] && ![(UITextView *)responder isEditable]) return nil;
        if ([responder isKindOfClass:UIControl.class] && ![(UIControl *)responder isEnabled]) return nil;
        return responder;
    }
    return nil;
}

static BOOL full_selection(id<UITextInput> input, NSInteger length) {
    UITextRange *selection = input.selectedTextRange;
    UITextPosition *first = selection.start, *last = selection.end;
    UITextPosition *start = input.beginningOfDocument, *end = input.endOfDocument;
    return first && last && start && end &&
        selection.isEmpty == (length == 0) &&
        [input offsetFromPosition:start toPosition:end] == length &&
        [input comparePosition:first toPosition:start] == NSOrderedSame &&
        [input comparePosition:last toPosition:end] == NSOrderedSame;
}

static BOOL valid_point(CGPoint point, CGRect bounds) {
    return isfinite(point.x) && isfinite(point.y) && CGRectContainsPoint(bounds, point);
}

enum { ContactLimit = 5, TapDuration = 50, TapGap = 80 };

static BOOL numeric(id value) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID();
}

static BOOL read_point(id x, id y, CGPoint *point) {
    if (!numeric(x) || !numeric(y)) return NO;
    *point = CGPointMake([x doubleValue], [y doubleValue]);
    return isfinite(point->x) && isfinite(point->y);
}

enum { PointerIdleMS = 5000, PointerLifetimeMS = 60000, PointerCheckMS = 100 };

static BOOL pointer_identifier(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] != 32) return NO;
    for (NSUInteger i = 0; i < 32; ++i) {
        unichar c = [value characterAtIndex:i];
        if (!(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f')) return NO;
    }
    return YES;
}

// A live contact owns the adapter's existing UITouch between requests.
// Never retain a request or completion while waiting for the next phase.
@interface AppsimPointer : NSObject {
    NSDictionary *(*_surface)(void);
    NSString *_identifier;
    NSNumber *_revision;
    UIWindow *_window;
    __weak UIWindowScene *_scene;
    __weak UIView *_target;
    __weak UISheetPresentationController *_sheet;
    __weak UIView *_sheetWrapper;
    CGRect _viewport;
    CGPoint _point;
    int _taps;
    uint64_t _began, _last;
    dispatch_source_t _timer;
    BOOL _sending, _cancelPending;
}
+ (NSString *)handle:(NSDictionary *)request surface:(NSDictionary *(*)(void))surface;
+ (NSString *)admitGesture;
- (NSString *)invalidity;
- (NSString *)cancel;
@end

static AppsimPointer *activePointer;

@implementation AppsimPointer

- (uint64_t)expiry {
    return MIN(_began + PointerLifetimeMS, _last + PointerIdleMS);
}

// Capture the original system wrapper before delivering the press. A
// replacement presentation must not inherit an existing contact.
- (void)rememberSheet {
    UIViewController *owner = _window.rootViewController.presentedViewController;
    for (NSUInteger depth = 0; owner && depth < 32; ++depth, owner = owner.presentedViewController) {
        UIPresentationController *presentation = owner.presentationController;
        if (![presentation isKindOfClass:UISheetPresentationController.class]) continue;
        UIView *wrapper = presentation.presentedView;
        if (wrapper && wrapper != owner.viewIfLoaded && wrapper != _target &&
            wrapper.superview == presentation.containerView && [_target isDescendantOfView:wrapper]) {
            _sheet = (UISheetPresentationController *)presentation;
            _sheetWrapper = wrapper;
            return;
        }
    }
}

// During interactive dismissal UIKit can set the wrapper's model alpha to
// zero before the visible sheet has left the screen. Permit only its own pan
// on the original contact, never a transparent app view or an unrelated drag.
- (BOOL)isDismissingSheetWrapper:(UIView *)view {
    if (activePointer != self || view != _sheetWrapper ||
        !appsim_contact_drives_pan(_window, _target, view)) return NO;
    UISheetPresentationController *sheet = _sheet;
    UIViewController *owner = sheet.presentedViewController;
    id<UIViewControllerTransitionCoordinator> transition = owner.transitionCoordinator;
    CALayer *visible = view.layer.presentationLayer;
    return owner.isBeingDismissed && owner.presentationController == sheet &&
        sheet.presentedView == view && view.superview == sheet.containerView &&
        transition.isInteractive && transition.initiallyInteractive && !transition.isCancelled &&
        transition.containerView == sheet.containerView &&
        [transition viewControllerForKey:UITransitionContextFromViewControllerKey] == owner &&
        [transition viewControllerForKey:UITransitionContextToViewControllerKey] == owner.presentingViewController &&
        !visible.hidden && visible.opacity > 0;
}

- (NSString *)invalidity {
    if (continuous_ms() >= self.expiry) return @"deadline";
    NSDictionary *geometry = _surface();
    if (!geometry) return @"no_surface";
    if (![geometry[@"revision"] isEqual:_revision]) return @"stale_geometry";
    // A drag may cross other views. Follow the original target without
    // hitting a replacement view, even after a scroll or layout change.
    UIView *view = _target;
    if (!view || view.window != _window || !_scene || _window.windowScene != _scene ||
        !valid_point(_point, _window.bounds)) return @"no_surface";
    for (; view; view = view.superview) {
        if (view.hidden || !view.userInteractionEnabled ||
            (view.alpha <= 0 && ![self isDismissingSheetWrapper:view])) return @"no_surface";
        if (view == _window) return continuous_ms() >= self.expiry ? @"deadline" : nil;
    }
    return @"no_surface";
}

- (NSString *)send:(UITouchPhase)phase {
    BOOL terminal = phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled;
    BOOL failed = YES;
    _sending = YES;
    @try {
        failed = agent_touch(_window, &_point, 1, phase, CGVectorMake(0, 0), _taps) != nil;
    } @catch (NSException *exception) {
        failed = YES;
    } @finally {
        _sending = NO;
        if (terminal || failed) {
            // The adapter discards its contacts after a terminal event or
            // a failed dispatch. Never repeat an uncertain terminal event.
            if (_timer) dispatch_source_cancel(_timer);
            _timer = nil;
            if (activePointer == self) activePointer = nil;
        }
    }
    if (!terminal && !failed && (_cancelPending || continuous_ms() >= self.expiry)) {
        [self cancel];
        return @"input_failed";
    }
    return failed ? @"input_failed" : nil;
}

- (NSString *)cancel {
    if (activePointer != self) return nil;
    if (_sending) {
        // A synchronous UI callback must not mutate the event in flight.
        _cancelPending = YES;
        return nil;
    }
    return [self send:UITouchPhaseCancelled];
}

- (void)scheduleCheck {
    uint64_t now = continuous_ms(), expiry = self.expiry;
    uint64_t delay = now < expiry ? MIN(expiry - now, PointerCheckMS) : 0;
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
}

- (void)check {
    if (activePointer != self) return;
    @try {
        if ([self invalidity]) [self cancel];
        else if (activePointer == self) [self scheduleCheck];
    } @catch (NSException *exception) {
        [self cancel];
    }
}

- (NSString *)beginBefore:(uint64_t)deadline {
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!_timer) return @"input_failed";
    __weak AppsimPointer *weak = self;
    dispatch_source_set_event_handler(_timer, ^{ [weak check]; });
    [self scheduleCheck];
    dispatch_activate(_timer);
    if (continuous_ms() >= deadline) {
        dispatch_source_cancel(_timer);
        _timer = nil;
        return @"deadline";
    }
    activePointer = self;
    return [self send:UITouchPhaseBegan];
}

+ (NSString *)admitGesture {
    AppsimPointer *contact = activePointer;
    if (!contact) return nil;
    if (contact->_sending) return @"conflict";
    // A timer can be delayed while the main thread is busy. Do not let
    // an expired contact reserve the adapter after the app wakes up.
    if ([contact invalidity]) return [contact cancel];
    return @"conflict";
}

+ (NSString *)handle:(NSDictionary *)request surface:(NSDictionary *(*)(void))surface {
    NSString *identifier = request[@"pointer_id"];
    if (!pointer_identifier(identifier)) return @"invalid_request";
    AppsimPointer *contact = activePointer;
    if ([request[@"cmd"] isEqual:@"pointer_cancel"]) {
        // Private disconnect cleanup is bound to the engine's unique contact
        // ID. A late cleanup cannot cancel a newer press on a different link.
        if (!contact || ![contact->_identifier isEqual:identifier]) return nil;
        return [contact cancel];
    }
    NSString *phase = request[@"phase"];
    BOOL begin = [phase isEqual:@"begin"], move = [phase isEqual:@"move"];
    BOOL end = [phase isEqual:@"end"], cancel = [phase isEqual:@"cancel"];
    NSNumber *revision = request[@"revision"], *taps = request[@"tap_count"];
    CGPoint point;
    if (!(begin || move || end || cancel) ||
        !numeric(revision) || CFNumberIsFloatType((__bridge CFNumberRef)revision) ||
        [revision compare:@0] == NSOrderedAscending ||
        !read_point(request[@"x"], request[@"y"], &point)) return @"invalid_request";
    if (begin) {
        if (!numeric(taps) || CFNumberIsFloatType((__bridge CFNumberRef)taps) ||
            (![taps isEqual:@1] && ![taps isEqual:@2])) return @"invalid_request";
    } else if (taps) return @"invalid_request";

    uint64_t deadline = [request[@"deadline"] unsignedLongLongValue];
    if (continuous_ms() >= deadline) return @"deadline";
    if (begin) {
        NSString *conflict = [self admitGesture];
        if (conflict) return conflict;
        NSDictionary *geometry = surface();
        if (!geometry) return @"no_surface";
        if (![geometry[@"revision"] isEqual:revision]) return @"stale_geometry";
        CGRect viewport = CGRectMake(0, 0, [geometry[@"width"] doubleValue], [geometry[@"height"] doubleValue]);
        if (!valid_point(point, viewport)) return @"outside_surface";
        UIWindow *window = agent_window(point);
        if (!window || !valid_point(point, window.bounds)) return @"outside_surface";
        contact = [AppsimPointer new];
        contact->_surface = surface;
        contact->_identifier = [identifier copy];
        contact->_revision = revision;
        contact->_window = window;
        contact->_scene = window.windowScene;
        contact->_target = [window hitTest:point withEvent:nil];
        [contact rememberSheet];
        contact->_viewport = viewport;
        contact->_point = point;
        contact->_taps = taps.intValue;
        contact->_began = contact->_last = continuous_ms();
        // Hit testing can run app code and invalidate the sampled geometry.
        NSString *error = [contact invalidity];
        if (error) return error;
        return [contact beginBefore:deadline];
    }

    if (!contact || ![contact->_identifier isEqual:identifier]) return @"invalid_request";
    if (contact->_sending) return @"conflict";
    NSString *error = [contact invalidity];
    if (!error && ![contact->_revision isEqual:revision]) error = @"stale_geometry";
    if (!error && (!valid_point(point, contact->_viewport) ||
                   !valid_point(point, contact->_window.bounds))) error = @"outside_surface";
    // Check and refresh from one clock sample. An expired contact cannot be
    // revived by a keepalive that was already buffered before a long stall.
    uint64_t now = continuous_ms();
    if (!error && (now >= deadline || now >= contact.expiry)) error = @"deadline";
    if (error || cancel) return [contact cancel] ?: error;
    if (activePointer != contact) return @"no_surface";

    // A stationary move is a keepalive. Sending it to UIKit would change
    // a tap into a drag and disturb long-press recognizers.
    BOOL changed = !CGPointEqualToPoint(point, contact->_point);
    if (move) contact->_last = now;
    if (changed) {
        contact->_point = point;
        if ([contact send:UITouchPhaseMoved]) return @"input_failed";
    }
    if (move) return nil;
    // A lift at a different position needs a final moved event. It can
    // synchronously remove the target, change orientation or exhaust time.
    if (changed && ([contact invalidity] || continuous_ms() >= deadline || activePointer != contact)) {
        [contact cancel];
        return @"input_failed";
    }
    return [contact send:UITouchPhaseEnded];
}
@end

void appsim_pointer_cancel(void) {
    appsim_home_cancel();
    [activePointer cancel];
}

// There is exactly one scheduled continuation per active request. Never
// sleep on the main queue or enqueue all future events up front.
@interface AppsimInteraction : NSObject {
    NSDictionary *(*_surface)(void);
    void (^_completion)(NSDictionary *);
    NSNumber *_revision;
    uint64_t _deadline;

    NSString *_text;
    id<UIKeyInput> _field;
    NSUInteger _index;

    UIWindow *_window;
    CGPoint _origin[ContactLimit], _destination[ContactLimit], _current[ContactLimit];
    int _count, _tap;
    CGVector _direction;
    BOOL _moving, _pressed, _arrived, _doubleTap;
    uint64_t _duration, _began;
}
- (void)start:(NSDictionary *)request surface:(NSDictionary *(*)(void))surface
    completion:(void (^)(NSDictionary *))completion;
@end

@implementation AppsimInteraction

- (void)finish:(NSString *)error {
    if (!_completion) return;
    if (_pressed) {
        _pressed = NO;
        // Release the original contact even on a late wake or a changed
        // surface. Never convert a cancellation into a successful lift.
        @try {
            agent_touch(_window, _current, _count, UITouchPhaseCancelled, _direction, _tap);
        } @catch (NSException *exception) {
            error = @"input_failed";
        }
    }
    void (^reply)(NSDictionary *) = _completion;
    _completion = nil;
    _field = nil;
    _text = nil;
    _window = nil;
    reply(error ? @{@"error": error} : @{@"dispatched": @YES});
}

- (NSString *)preflight {
    if (continuous_ms() >= _deadline) return @"deadline";
    NSDictionary *geometry = _surface();
    if (!geometry) return @"no_surface";
    if (![geometry[@"revision"] isEqual:_revision]) return @"stale_geometry";
    return nil;
}

- (void)advanceAfter:(uint64_t)milliseconds {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, milliseconds * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        @try {
            // A change after dispatch can leave a partial effect. Only the
            // initial checks may report a definite pre-dispatch rejection.
            if ([self preflight]) {
                [self finish:@"input_failed"];
            } else if (self->_text) {
                [self typeNext];
            } else {
                [self moveOrRelease];
            }
        } @catch (NSException *exception) {
            [self finish:@"input_failed"];
        }
    });
}

- (void)typeNext {
    // A delegate can move focus synchronously. Do not send the rest of the
    // string to a second field, even when both fields accept text.
    if (focused_input() != _field) {
        [self finish:_index ? @"input_failed" : @"no_focus"];
        return;
    }
    NSRange range = [_text rangeOfComposedCharacterSequenceAtIndex:_index];
    NSString *key = [_text substringWithRange:range];
    if (continuous_ms() >= _deadline) {
        [self finish:_index ? @"input_failed" : @"deadline"];
        return;
    }
    NSString *replacement = [key isEqualToString:@"\b"] ? @"" : key;
    NSString *error = appsim_keyboard_commit(_field, replacement, ^BOOL{
        return focused_input() == self->_field && ![self preflight];
    });
    if (error) {
        [self finish:error];
        return;
    }
    _index = NSMaxRange(range);
    if (_index == _text.length) {
        // The command inserts literal graphemes. Refresh only the visible
        // shift state for the next keyboard touch.
        appsim_keyboard_did_edit(_field);
        [self finish:nil];
    } else [self advanceAfter:5];
}

- (NSString *)checkEditor:(UIView<UITextInput> *)input inWindow:(UIWindow *)window {
    NSString *error = [self preflight];
    if (error) return error;
    if (input.markedTextRange) return @"conflict";
    if (([input respondsToSelector:@selector(isEditable)] && !input.isEditable) ||
        !window || input.window != window || focused_input() != input) return @"no_focus";
    return continuous_ms() >= _deadline ? @"deadline" : nil;
}

- (NSString *)fill:(NSString *)text {
    if (!numeric(_revision) || CFNumberIsFloatType((__bridge CFNumberRef)_revision) ||
        [_revision compare:@0] == NSOrderedAscending || !appsim_valid_replacement(text, 512)) return @"invalid_request";
    id<UIKeyInput> field = focused_input();
    if (!field) return @"no_focus";
    if ([field isKindOfClass:UITextField.class]) {
        if ([text containsString:@"\n"]) return @"invalid_request";
    } else if (![field isKindOfClass:UITextView.class]) return @"unsupported";

    // Retain the exact editor for this main-queue turn. A surface revision
    // does not identify the first responder. Never commit an IME composition.
    UIView<UITextInput> *input = (id)field;
    UIWindow *window = input.window;
    if (input.markedTextRange) return @"conflict";
    UITextPosition *start = input.beginningOfDocument, *end = input.endOfDocument;
    if (!start || !end) return @"unsupported";
    UITextRange *all = [input textRangeFromPosition:start toPosition:end];
    NSInteger length = [input offsetFromPosition:start toPosition:end];
    if (!all || length < 0 || length == NSNotFound || all.isEmpty != (length == 0)) return @"unsupported";
    NSString *error = [self checkEditor:input inWindow:window];
    if (error) return error;
    if (!length && !text.length) return nil;

    // Selection can synchronously call app code. From here on a failure
    // has an uncertain outcome. Never retry against a new editor or range.
    appsim_forget_selection();
    input.selectedTextRange = all;
    if (continuous_ms() >= _deadline || input.window != window || focused_input() != input ||
        input.markedTextRange || !full_selection(input, length) ||
        [self checkEditor:input inWindow:window]) return @"input_failed";

    error = appsim_keyboard_commit(input, text, ^BOOL{
        return ![self checkEditor:input inWindow:window] && full_selection(input, length) &&
            focused_input() == input && continuous_ms() < self->_deadline;
    });
    if (error) return error;
    appsim_keyboard_did_edit(input);
    return nil;
}

- (NSString *)prepareContacts:(NSDictionary *)request {
    NSString *command = request[@"cmd"];
    BOOL multi = [command isEqual:@"multi_touch"];
    BOOL paths = multi || [command isEqual:@"swipe"];
    _doubleTap = [command isEqual:@"double_tap"];
    _tap = 1;
    if (_doubleTap || [command isEqual:@"touch"]) {
        _duration = TapDuration;
    } else {
        NSNumber *ms = request[@"ms"];
        if (!numeric(ms) || CFNumberIsFloatType((__bridge CFNumberRef)ms) ||
            ms.longLongValue < 50 || ms.longLongValue > 4000) return @"invalid_request";
        _duration = ms.unsignedLongLongValue;
    }
    NSArray *points = multi ? request[@"points"] : @[request];
    if (![points isKindOfClass:NSArray.class] || points.count < (multi ? 2 : 1) ||
        points.count > ContactLimit) return @"invalid_request";
    _count = (int)points.count;

    // Validate the entire batch before the first contact. A UIKit event has
    // one window, even when its touches hit several different subviews.
    for (int i = 0; i < _count; ++i) {
        NSDictionary *point = points[i];
        if (![point isKindOfClass:NSDictionary.class] || (multi && point.count != 4) ||
            !read_point(point[@"x"], point[@"y"], &_origin[i])) return @"invalid_request";
        _current[i] = _destination[i] = _origin[i];
        if (paths && !read_point(point[@"to_x"], point[@"to_y"], &_destination[i]))
            return @"invalid_request";
        // The helper uses direction only to decide whether to let a scroll
        // view handle the gesture. A pinch can have zero average motion.
        if (_destination[i].x != _origin[i].x) _direction.dx = _destination[i].x - _origin[i].x;
        if (_destination[i].y != _origin[i].y) _direction.dy = _destination[i].y - _origin[i].y;
    }
    _moving = _direction.dx != 0 || _direction.dy != 0;
    for (int i = 0; i < _count; ++i) {
        UIWindow *window = agent_window(_origin[i]);
        if (!window || (i && window != _window) || !valid_point(_origin[i], window.bounds) ||
            !valid_point(_destination[i], window.bounds)) return @"outside_surface";
        _window = window;
    }
    return nil;
}

- (void)beginContacts {
    _began = continuous_ms();
    uint64_t remaining = _doubleTap && _tap == 1 ? 2 * _duration + TapGap : _duration;
    if (_began + remaining >= _deadline) {
        [self finish:_tap == 1 ? @"deadline" : @"input_failed"];
        return;
    }
    _pressed = YES;
    if (agent_touch(_window, _current, _count, UITouchPhaseBegan, _direction, _tap)) {
        [self finish:@"input_failed"];
        return;
    }
    [self advanceAfter:_moving ? 16 : 50];
}

- (void)moveOrRelease {
    if (_window.hidden || !_window.windowScene || _window.alpha <= 0) {
        [self finish:@"input_failed"];
        return;
    }
    for (int i = 0; i < _count; ++i) {
        if (!valid_point(_current[i], _window.bounds) || !valid_point(_destination[i], _window.bounds)) {
            [self finish:@"input_failed"];
            return;
        }
    }
    if (!_pressed) {
        // Only the inter-tap interval has no active contacts. The first tap
        // may already have changed windows or consumed the remaining budget.
        if (agent_window(_origin[0]) != _window || [self preflight]) [self finish:@"input_failed"];
        else [self beginContacts];
        return;
    }
    uint64_t now = continuous_ms();
    if (now >= _deadline) {
        [self finish:@"input_failed"];
        return;
    }
    uint64_t elapsed = now - _began;
    if (_moving && !_arrived) {
        // Sample elapsed time so a busy app skips obsolete midpoints instead
        // of receiving a burst of delayed movements.
        _arrived = elapsed >= _duration;
        CGFloat fraction = _arrived ? 1 : (CGFloat)elapsed / (CGFloat)_duration;
        for (int i = 0; i < _count; ++i) {
            CGPoint a = _origin[i], b = _destination[i];
            _current[i] = _arrived ? b : CGPointMake(a.x + (b.x - a.x) * fraction,
                                                      a.y + (b.y - a.y) * fraction);
        }
        if (agent_touch(_window, _current, _count, UITouchPhaseMoved, _direction, _tap)) {
            [self finish:@"input_failed"];
            return;
        }
        if (_arrived) {
            [self advanceAfter:0];
            return;
        }
    }
    if (elapsed < _duration) {
        [self advanceAfter:MIN(_duration - elapsed, _moving ? 16 : 50)];
        return;
    }
    NSString *error = agent_touch(_window, _current, _count, UITouchPhaseEnded, _direction, _tap);
    _pressed = NO;
    if (error) {
        [self finish:@"input_failed"];
    } else if (_doubleTap && _tap == 1) {
        _tap = 2;
        [self advanceAfter:TapGap];
    } else {
        [self finish:nil];
    }
}

- (void)start:(NSDictionary *)request surface:(NSDictionary *(*)(void))surface
    completion:(void (^)(NSDictionary *))completion {
    _surface = surface;
    _completion = [completion copy];
    _revision = request[@"revision"];
    _deadline = [request[@"deadline"] unsignedLongLongValue];
    @try {
        NSString *error = [self preflight];
        if (error) {
            [self finish:error];
            return;
        }
        NSString *command = request[@"cmd"];
        if ([command isEqual:@"fill"]) {
            [self finish:[self fill:request[@"text"]]];
            return;
        }
        if ([command isEqual:@"key"]) {
            NSString *key = request[@"key"];
            if (!appsim_key_valid(key)) {
                [self finish:@"invalid_request"];
                return;
            }
            _field = focused_input();
            if (!_field) {
                [self finish:@"no_focus"];
                return;
            }
            error = [self preflight];
            [self finish:error ?: appsim_edit_key(_field, key, ^BOOL{
                return focused_input() == self->_field && ![self preflight];
            })];
            return;
        }
        if ([command isEqual:@"type"]) {
            _text = request[@"text"];
            if (![_text isKindOfClass:NSString.class] || !_text.length ||
                [_text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 512) {
                [self finish:@"invalid_request"];
                return;
            }
            _field = focused_input();
            if (!_field) {
                [self finish:@"no_focus"];
                return;
            }
            // Reject a known-impossible text budget before changing the
            // field. Count graphemes, since a composed character is one key.
            uint64_t keys = 0;
            for (NSUInteger i = 0; i < _text.length; keys++) {
                i = NSMaxRange([_text rangeOfComposedCharacterSequenceAtIndex:i]);
            }
            if (continuous_ms() + 5 * (keys - 1) >= _deadline) {
                [self finish:@"deadline"];
                return;
            }
            [self typeNext];
            return;
        }
        // Hit testing can execute app code. Verify the surface and remaining
        // budget again before the first call that can deliver an effect.
        error = [self prepareContacts:request] ?: [self preflight];
        if (error) [self finish:error];
        else [self beginContacts];
    } @catch (NSException *exception) {
        [self finish:@"input_failed"];
    }
}

@end

BOOL appsim_interact(NSDictionary *request, NSDictionary *(*surface)(void),
                     void (^completion)(NSDictionary *reply)) {
    NSString *command = request[@"cmd"];
    BOOL pointer = [command isEqual:@"pointer"] || [command isEqual:@"pointer_cancel"];
    BOOL adjust = [command isEqual:@"adjust"];
    if (!pointer && !adjust && ![command isEqual:@"type"] && ![command isEqual:@"key"] &&
        ![command isEqual:@"fill"] && ![command isEqual:@"swipe"] &&
        ![command isEqual:@"long_press"] && ![command isEqual:@"touch"] &&
        ![command isEqual:@"double_tap"] && ![command isEqual:@"multi_touch"]) return NO;
    if (appsim_background()) {
        completion(appsim_home_input(request, surface()));
        return YES;
    }
    static __weak AppsimInteraction *batch;
    NSString *error = nil;
    @try {
        if (pointer) {
            if (batch && [command isEqual:@"pointer"]) error = @"conflict";
            else error = [AppsimPointer handle:request surface:surface];
        } else {
            error = batch ? @"conflict" : [AppsimPointer admitGesture];
        }
    } @catch (NSException *exception) {
        appsim_pointer_cancel();
        error = @"input_failed";
    }
    if (pointer || error) {
        completion(error ? @{@"error": error} : @{@"dispatched": @YES});
        return YES;
    }
    // An adjustment shares gesture admission but uses a fresh accessibility
    // hit in control.m. It must never become a touch or enter the text path.
    if (adjust) return NO;
    AppsimInteraction *interaction = [AppsimInteraction new];
    batch = interaction;
    [interaction start:request surface:surface completion:^(NSDictionary *reply) {
        batch = nil;
        completion(reply);
    }];
    return YES;
}
