#import "phone_keyboard.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern double phW, phH;
extern BOOL phLand;

static const NSTimeInterval transitionDuration = 0.25;
static __weak UIResponder *editingField;
static BOOL visible;
static CGFloat accessoryHeight;
static CGFloat keyHeight(void) { return phLand ? 209 : 336; }

// Keep the app's view intact. Its recognizers and targets belong to the
// editor. A framework can change the height constraint in setFrame: so
// never resize the accessory to the full occluded rectangle.
@interface AppsimKeyboardHost : UIView
@property(nonatomic, strong) UIView *keys;
@property(nonatomic, weak) UIView *accessory;
@property(nonatomic, strong) UIView *holder;
@end

@implementation AppsimKeyboardHost
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.autoresizesSubviews = NO;
        _holder = [[UIView alloc] initWithFrame:CGRectZero];
        _holder.autoresizesSubviews = NO;
        _holder.clipsToBounds = YES;
        [self addSubview:_holder];
    }
    return self;
}
- (void)setAccessory:(UIView *)accessory {
    if (_accessory == accessory && (!accessory || accessory.superview == _holder)) return;
    if (_accessory.superview == _holder) [_accessory removeFromSuperview];
    _accessory = nil;
    if (accessory && !accessory.superview && !accessory.window) {
        _accessory = accessory;
        [_holder addSubview:accessory];
    }
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds);
    CGFloat height = CGRectGetHeight(self.bounds);
    CGFloat bar = MAX(0, height - keyHeight());
    _keys.frame = CGRectMake(0, bar, width, height - bar);
    _holder.hidden = !_accessory || bar <= 0;
    if (!_holder.hidden && _accessory.superview == _holder) {
        _holder.frame = CGRectMake(0, 0, width, bar);
        if (!CGRectEqualToRect(_accessory.frame, _holder.bounds)) _accessory.frame = _holder.bounds;
    }
}
@end

static AppsimKeyboardHost *keyboardPanel;

static UIView *accessoryForEditor(UIResponder *editor, CGFloat *height) {
    *height = 0;
    if (!editor.isFirstResponder || editor.inputView || editor.inputAccessoryViewController) return nil;
    UIView *view = editor.inputAccessoryView;
    if (!view || view.hidden || [view isKindOfClass:UIWindow.class] ||
        [view isDescendantOfView:(UIView *)editor] || [(UIView *)editor isDescendantOfView:view]) return nil;
    // UIKit can already be presenting the view on a separate input surface.
    // Never take a view from another owner or change the editor's property.
    if ((view.superview || view.window) && view.superview != keyboardPanel.holder) return nil;

    CGFloat size = CGRectGetHeight(view.bounds);
    CGFloat width = phLand ? phH : phW;
    if (size <= 0) size = view.intrinsicContentSize.height;
    if (size <= 0) {
        size = [view systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                  withHorizontalFittingPriority:UILayoutPriorityRequired
                        verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    }
    if (!isfinite(size) || size <= 0 || size > MIN(phH, phW) - 209 - 14) return nil;
    *height = size;
    return view;
}

// Notifications use a full keyboard just below the screen when hidden.
// Queries report only the part of the screen occupied by the keyboard.
static CGRect transitionFrame(BOOL shown) {
    CGFloat width = phLand ? phH : phW;
    CGFloat height = phLand ? phW : phH;
    CGFloat panelHeight = keyHeight() + accessoryHeight;
    return CGRectMake(0, shown ? height - panelHeight : height, width, panelHeight);
}

BOOL keyboard_up(void) {
    return visible;
}

CGRect keyboard_frame(void) {
    return visible ? transitionFrame(YES) : CGRectZero;
}

// Newer SwiftUI hosts read keyboard geometry through a path that supplies
// no occlusion on the Mac. Keep the older notification path available to
// the keyboard handlers, leaving other SwiftUI version checks unchanged.
extern bool swiftUILinkedAfter(uint32_t)
    __asm__("_$s7SwiftUI17isLinkedOnOrAfterySbAA9SemanticsVF") __attribute__((weak_import));
extern uint32_t swiftUIV7(void)
    __asm__("_$s7SwiftUI9SemanticsV2v7ACvgZ") __attribute__((weak_import));

static atomic_uintptr_t keyboardCaller;
static _Thread_local bool forwardingKeyboardEvent;

static bool keyboardLinkedAfter(uint32_t version) {
    if (!swiftUILinkedAfter) return false;
    uintptr_t anchor = atomic_load(&keyboardCaller);
    if ((!anchor && !forwardingKeyboardEvent) || !swiftUIV7 || version != swiftUIV7())
        return swiftUILinkedAfter(version);

    // Learn the first v7 check during main-thread delivery. The nearby
    // handlers also query this version after the notification returns.
    uintptr_t caller = (uintptr_t)__builtin_return_address(0) & 0x7fffffffffULL;
    if (!anchor && forwardingKeyboardEvent && NSThread.isMainThread) {
        anchor = caller;
        atomic_store(&keyboardCaller, anchor);
    }
    if (anchor && caller > anchor - 0x2000 && caller < anchor + 0x2000) return false;
    return swiftUILinkedAfter(version);
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } keyboardHook = {
    (const void *)keyboardLinkedAfter, (const void *)swiftUILinkedAfter
};

static void forwardToHosts(UIView *view, SEL handler, NSNotification *event) {
    if ([view respondsToSelector:handler]) {
        bool previous = forwardingKeyboardEvent;
        forwardingKeyboardEvent = true;
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(view, handler, event);
        } @finally {
            forwardingKeyboardEvent = previous;
        }
    }
    for (UIView *child in view.subviews.copy) forwardToHosts(child, handler, event);
}

static void notifySwiftUI(UIWindow *window, NSNotification *event) {
    NSString *handler;
    if ([event.name isEqual:UIKeyboardWillChangeFrameNotification])
        handler = @"legacyKeyboardFrameWillChangeWithNotification:";
    else if ([event.name isEqual:UIKeyboardWillShowNotification])
        handler = @"legacyKeyboardWillShowWithNotification:";
    else if ([event.name isEqual:UIKeyboardWillHideNotification])
        handler = @"legacyKeyboardWillHideWithNotification:";
    else return;
    // Older hosts already observe the notifications directly.
    if (window && swiftUILinkedAfter && swiftUIV7 && swiftUILinkedAfter(swiftUIV7()))
        forwardToHosts(window, NSSelectorFromString(handler), event);
}

// UIKit's tracking guide backs each view's keyboardLayoutGuide. Dispatch
// the geometry setters using the runtime ABI, including the BOOL result of
// changeSizingConstants:. No return value is needed for layout.
static NSInvocation *geometryUpdate(id target, NSString *name, void *value, size_t size) {
    SEL selector = NSSelectorFromString(name);
    if (![target respondsToSelector:selector]) return nil;
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (signature.numberOfArguments != 3) return nil;
    const char *type = [signature getArgumentTypeAtIndex:2];
    NSUInteger bytes = 0;
    if (*type != '{' || !NSGetSizeAndAlignment(type, &bytes, NULL) || bytes != size) return nil;
    NSInvocation *update = [NSInvocation invocationWithMethodSignature:signature];
    update.target = target;
    update.selector = selector;
    [update setArgument:value atIndex:2];
    return update;
}

static BOOL followsKeyboard(id guide, SEL selector) {
    return visible;
}

static void updateTrackingGuide(UIWindow *window, BOOL shown) {
    SEL getter = NSSelectorFromString(@"_primaryKeyboardTrackingGuide");
    if (![window respondsToSelector:getter]) return;
    NSMethodSignature *signature = [window methodSignatureForSelector:getter];
    if (signature.numberOfArguments != 2 || signature.methodReturnType[0] != '@') return;
    id guide = ((id (*)(id, SEL))objc_msgSend)(window, getter);
    CGSize size = transitionFrame(YES).size;
    if (!shown) size.height = 0;
    UIOffset offset = UIOffsetZero;
    NSInvocation *resize = geometryUpdate(guide, @"changeSizingConstants:", &size, sizeof(size));
    NSInvocation *move = geometryUpdate(guide, @"changeOffsetConstants:", &offset, sizeof(offset));
    if (!resize || !move) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL follows = NSSelectorFromString(@"shouldFollowCurrentKeyboard");
        Method method = class_getInstanceMethod([guide class], follows);
        NSMethodSignature *query = [guide methodSignatureForSelector:follows];
        if (method && query.numberOfArguments == 2 && !strcmp(query.methodReturnType, @encode(BOOL)))
            method_setImplementation(method, (IMP)followsKeyboard);
    });
    [resize invoke];
    [move invoke];
    [UIView animateWithDuration:transitionDuration animations:^{ [window layoutIfNeeded]; }];
}

// UIKit positions alerts using a separate alignment view.
static void alignAlerts(UIView *view, CGRect frame) {
    if ([view isKindOfClass:NSClassFromString(@"_UIKeyboardLayoutAlignmentView")]) {
        NSInvocation *update = geometryUpdate(view, @"_updateConstraintsToMatchKeyboardFrame:",
                                             &frame, sizeof(frame));
        if (update) {
            [update invoke];
            [UIView animateWithDuration:transitionDuration animations:^{ [view.superview layoutIfNeeded]; }];
        }
    }
    for (UIView *child in view.subviews) alignAlerts(child, frame);
}

// The panel owns rotation and has already posted the change and resized
// the guide. Reuse that event without starting a second show transition.
void appsim_keyboard_notify_layout(UIWindow *window, NSNotification *change) {
    if (!visible || window != keyboardPanel.window) return;
    alignAlerts(window, transitionFrame(YES));
    notifySwiftUI(window, change);
}

static UIWindow *editingWindow(void) {
    return [(UIView *)editingField window];
}

UIView *appsim_keyboard_overlay(UIWindow *window) {
    UIResponder *editor = editingField;
    if (!visible || !window || keyboardPanel.superview != window ||
        !editor.isFirstResponder || editingWindow() != window || editor.inputView) return nil;
    return keyboardPanel;
}

// A scroll owner can replace the bottom inset for a keyboard and clamp
// the entire offset to its explicit insets. The implicit navigation-bar
// inset still matters. Protect a previously visible editor only during
// this notification, without scrolling a list back to its origin.
static UIScrollView *editorScroll(UIView *editor) {
    for (UIView *v = editor.superview; v; v = v.superview) {
        if (![v isKindOfClass:UIScrollView.class]) continue;
        UIScrollView *scroll = (UIScrollView *)v;
        if (!scroll.scrollEnabled || scroll.tracking || scroll.dragging || scroll.decelerating ||
            scroll.pagingEnabled || scroll.zooming || scroll.zoomScale != 1 ||
            scroll.contentInsetAdjustmentBehavior == UIScrollViewContentInsetAdjustmentNever)
            return nil;
        return scroll;
    }
    return nil;
}

void appsim_keyboard_post_frame(NSNotification *change) {
    UIView *editor = (UIView *)editingField;
    UIWindow *window = editor.window;
    UIScrollView *scroll = editorScroll(editor);
    const CGFloat epsilon = 0.5;
    CGFloat before = scroll.contentOffset.y;
    UIEdgeInsets insets = scroll.contentInset;
    CGFloat top = scroll.adjustedContentInset.top;
    BOOL candidate = window && scroll && before < -insets.top - epsilon &&
        before >= -top - epsilon &&
        CGRectGetMinY([editor convertRect:editor.bounds toView:scroll]) >= before + top - epsilon;

    [NSNotificationCenter.defaultCenter postNotification:change];

    if (!candidate || editor != editingField || window != editor.window ||
        scroll != editorScroll(editor) || scroll.contentInset.bottom == insets.bottom ||
        scroll.contentInset.top != insets.top || fabs(scroll.adjustedContentInset.top - top) > epsilon)
        return;
    CGPoint offset = scroll.contentOffset;
    if (fabs(offset.y + insets.top) > epsilon) return;
    CGRect field = [editor convertRect:editor.bounds toView:scroll];
    if (CGRectGetMinY(field) >= offset.y + top - epsilon ||
        CGRectGetMinY(field) < before + top - epsilon) return;

    // Keep selection changes and intentional scrolling under app control.
    // Never push the editor under the incoming keyboard to repair its top.
    CGRect keyboard = keyboard_frame();
    CGRect editorFrame = [editor convertRect:editor.bounds toView:window];
    CGFloat bottom = CGRectIsEmpty(keyboard) ? CGRectGetHeight(window.bounds) : CGRectGetMinY(keyboard);
    if (CGRectGetMaxY(editorFrame) + offset.y - before > bottom + epsilon) return;
    scroll.contentOffset = CGPointMake(offset.x, before);
}

static void postTransition(NSNotificationName name, BOOL shown) {
    NSDictionary *info = @{
        UIKeyboardFrameBeginUserInfoKey: [NSValue valueWithCGRect:transitionFrame(!shown)],
        UIKeyboardFrameEndUserInfoKey: [NSValue valueWithCGRect:transitionFrame(shown)],
        UIKeyboardAnimationDurationUserInfoKey: @(transitionDuration),
        UIKeyboardAnimationCurveUserInfoKey: @7,
        UIKeyboardIsLocalUserInfoKey: @YES,
    };
    NSNotification *event = [NSNotification notificationWithName:name object:UIScreen.mainScreen userInfo:info];
    if ([name isEqual:UIKeyboardWillChangeFrameNotification]) appsim_keyboard_post_frame(event);
    else [NSNotificationCenter.defaultCenter postNotification:event];
    notifySwiftUI(editingWindow(), event);
}

static void attachPanel(UIView *accessory, BOOL switching) {
    UIWindow *window = editingWindow();
    if (!window) return;
    if (!keyboardPanel) keyboardPanel = [[AppsimKeyboardHost alloc] initWithFrame:transitionFrame(YES)];
    UIView *keys = appsim_keyboard(editingField);
    if (keys != keyboardPanel.keys) {
        keyboardPanel.keys = keys;
        [keyboardPanel addSubview:keys];
    }
    if (!switching || keyboardPanel.window != window) keyboardPanel.frame = transitionFrame(YES);
    keyboardPanel.accessory = accessory;
    [window addSubview:keyboardPanel];
    if (switching) appsim_keyboard_sync_window(window);
    [keyboardPanel setNeedsLayout];
    [keyboardPanel layoutIfNeeded];
}

// Some framework views attach on the turn after editing begins. Refresh
// without rebuilding a page that a user may already have switched to.
static void refreshAccessory(UIResponder *editor) {
    if (!visible || editor != editingField || !editor.isFirstResponder || !editingWindow()) return;
    CGFloat height;
    UIView *view = accessoryForEditor(editor, &height);
    if (view == keyboardPanel.accessory && height == accessoryHeight) return;
    accessoryHeight = height;
    keyboardPanel.accessory = view;
    appsim_keyboard_sync_window(editingWindow());
    [keyboardPanel setNeedsLayout];
    [keyboardPanel layoutIfNeeded];
}

// reloadInputViews can replace, remove or resize a bar without a new
// editing notification. Let UIKit finish first, then sample the editor
// on the main queue. Out-of-date refreshes cannot mount on another field.
static void scheduleRefresh(UIResponder *editor) {
    static __weak UIResponder *queued;
    if (editor == queued) return;
    queued = editor;
    __weak UIResponder *pending = editor;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIResponder *current = pending;
        if (!current || current != queued) return;
        queued = nil;
        refreshAccessory(current);
    });
}

static void observeReload(Class cls) {
    SEL selector = @selector(reloadInputViews);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != 2) return;
    void (*original)(id, SEL) = (void (*)(id, SEL))method_getImplementation(method);
    IMP observer = imp_implementationWithBlock(^(UIResponder *editor) {
        original(editor, selector);
        if (NSThread.isMainThread && visible && editor == editingField) scheduleRefresh(editor);
    });
    // An inherited implementation must stay untouched on unrelated responders.
    class_replaceMethod(cls, selector, observer, method_getTypeEncoding(method));
}

static void setKeyboardVisible(BOOL shown) {
    static NSUInteger transition;
    if (!shown && !visible) return;
    UIResponder *editor = editingField;
    UIView *accessory = nil;
    if (shown) {
        accessory = accessoryForEditor(editor, &accessoryHeight);
        scheduleRefresh(editor);
        if (visible) {
            // Change occlusion on direct focus transfer without another show.
            attachPanel(accessory, YES);
            return;
        }
    }
    NSUInteger current = ++transition;
    visible = shown;
    updateTrackingGuide(editingWindow(), shown);
    alignAlerts(editingWindow(), transitionFrame(shown));
    postTransition(UIKeyboardWillChangeFrameNotification, shown);
    if (current != transition) return;
    postTransition(shown ? UIKeyboardWillShowNotification : UIKeyboardWillHideNotification, shown);
    if (current != transition) return;
    if (shown) {
        if (editor == editingField) attachPanel(accessory, NO);
    } else {
        keyboardPanel.accessory = nil;
        [keyboardPanel removeFromSuperview];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, transitionDuration * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        if (current != transition) return;
        postTransition(UIKeyboardDidChangeFrameNotification, shown);
        if (current != transition) return;
        postTransition(shown ? UIKeyboardDidShowNotification : UIKeyboardDidHideNotification, shown);
    });
}

__attribute__((constructor)) static void observeEditing(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    observeReload(UITextField.class);
    observeReload(UITextView.class);
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UITextFieldTextDidBeginEditingNotification,
                                      UITextViewTextDidBeginEditingNotification]) {
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *event) {
            // A custom input view can take focus before the deferred end
            // callback for the previous editor. Retire that panel and its
            // tracking guide while the previous window is still known.
            if (([event.object isKindOfClass:UITextView.class] && ![event.object isEditable]) ||
                [event.object inputView]) {
                setKeyboardVisible(NO);
                editingField = nil;
                return;
            }
            editingField = event.object;
            setKeyboardVisible(YES);
        }];
    }
    for (NSNotificationName name in @[UITextFieldTextDidEndEditingNotification,
                                      UITextViewTextDidEndEditingNotification]) {
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *event) {
            // Let another field claim focus before hiding the shared panel.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (!editingField.isFirstResponder) setKeyboardVisible(NO);
            });
        }];
    }
}
