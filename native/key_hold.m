#import "key_hold.h"
#import "phone_key.h"
#import "phone_keyboard.h"
#import "text_selection.h"

@implementation AppsimKeyHold {
    __weak UIResponder<UIKeyInput> *_field;
    __weak UILongPressGestureRecognizer *_gesture;
    NSTimer *_timer;
    BOOL _cursor;
    CGFloat _origin;
    NSInteger _step;
}

- (instancetype)initWithField:(UIResponder<UIKeyInput> *)field {
    if ((self = [super init])) _field = field;
    return self;
}

- (void)attach:(AppsimPhoneKey *)key {
    if (![key.token isEqual:@"space"] && ![key.token isEqual:@"delete"]) return;
    if (![_field isKindOfClass:UITextField.class] && ![_field isKindOfClass:UITextView.class]) return;
    UILongPressGestureRecognizer *press =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(hold:)];
    press.minimumPressDuration = .4;
    press.cancelsTouchesInView = YES;
    [key addGestureRecognizer:press];
}

- (BOOL)active { return _gesture != nil; }

- (void)showLabels:(BOOL)visible {
    for (AppsimPhoneKey *key in _gesture.view.superview.subviews) {
        if (![key isKindOfClass:AppsimPhoneKey.class] || [key.token isEqual:@"dismiss"]) continue;
        for (UIView *part in key.subviews) part.hidden = !visible;
    }
}

- (void)cancel {
    [_timer invalidate];
    _timer = nil;
    if (_cursor) [self showLabels:YES];
    _cursor = NO;
    _gesture = nil;
}

- (BOOL)current {
    UIWindow *window = _gesture.view.window;
    return window && _field.isFirstResponder && [(UIView *)_field window] == window &&
        appsim_keyboard_overlay(window) == _gesture.view.superview.superview;
}

- (void)erase {
    AppsimPhoneKey *key = (AppsimPhoneKey *)_gesture.view;
    if (![self current] ||
        !CGRectContainsPoint(CGRectInset(key.bounds, -8, -8), [_gesture locationInView:key]) ||
        !appsim_keyboard_repeat_delete((id)_field, ^BOOL{ return [self current]; })) {
        [_timer invalidate];
        _timer = nil;
    }
}

- (void)moveCursor {
    id<UITextInput> input = (id)_field;
    CGFloat x = [_gesture locationInView:_gesture.view.superview].x;
    NSInteger step = (NSInteger)((x - _origin) / 12);
    NSInteger change = step - _step;
    if (!change || input.markedTextRange) return;
    _step = step;
    UITextRange *selection = input.selectedTextRange;
    if (!selection) return;
    UITextLayoutDirection direction = change > 0 ? UITextLayoutDirectionRight : UITextLayoutDirectionLeft;
    UITextPosition *cursor = selection.isEmpty ? selection.start : appsim_selection_edge(input, selection, direction);
    // Bound the work in one callback. Step by tokenizer boundaries without
    // copying the document or slicing a composed character into UTF-16 units.
    NSInteger count = MIN(labs(change), 32);
    if (!selection.isEmpty) --count;
    for (NSInteger i = 0; i < count; ++i) {
        UITextPosition *next = appsim_adjacent_character(input, cursor, direction);
        if (!next || [input comparePosition:cursor toPosition:next] == NSOrderedSame) break;
        cursor = next;
    }
    UITextRange *caret = [input textRangeFromPosition:cursor toPosition:cursor];
    if (caret && [self current] && !input.markedTextRange) {
        appsim_forget_selection();
        input.selectedTextRange = caret;
    }
}

- (void)hold:(UILongPressGestureRecognizer *)press {
    if (press.state == UIGestureRecognizerStateBegan) {
        if (_gesture) return;
        _gesture = press;
        if (![self current]) { [self cancel]; return; }
        AppsimPhoneKey *key = (AppsimPhoneKey *)press.view;
        _cursor = [key.token isEqual:@"space"];
        if (_cursor) {
            id<UITextInput> input = (id)_field;
            if (!input.selectedTextRange || input.markedTextRange) { [self cancel]; return; }
            _origin = [press locationInView:key.superview].x;
            _step = 0;
            [self showLabels:NO];
        } else {
            __weak AppsimKeyHold *owner = self;
            _timer = [NSTimer timerWithTimeInterval:.105 repeats:YES block:^(NSTimer *timer) {
                AppsimKeyHold *hold = owner;
                if (!hold || hold->_timer != timer) { [timer invalidate]; return; }
                [hold erase];
            }];
            [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
            [self erase];
        }
        return;
    }
    if (_gesture != press) return;
    if (press.state == UIGestureRecognizerStateChanged && [self current]) {
        if (_cursor) [self moveCursor];
        return;
    }
    [self cancel];
    appsim_keyboard_did_edit(_field);
}
@end
