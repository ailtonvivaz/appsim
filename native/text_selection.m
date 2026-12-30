#import "text_selection.h"

// Positions belong to one version of a document. Keep only the shape of
// the last accepted range between commands, never a position or a string.
typedef struct {
    NSInteger start, end, length;
} Selection;

static __weak UIView<UITextInput> *editor;
static __weak UIWindow *window;
static Selection previous;
static BOOL activeStart;

void appsim_forget_selection(void) {
    if (!NSThread.isMainThread) return;
    editor = nil;
    window = nil;
    previous = (Selection){0};
    activeStart = NO;
}

static void observeEditor(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[UITextFieldTextDidEndEditingNotification,
                                          UITextViewTextDidEndEditingNotification,
                                          UITextFieldTextDidChangeNotification,
                                          UITextViewTextDidChangeNotification]) {
            [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                if (NSThread.isMainThread && note.object == editor) appsim_forget_selection();
            }];
        }
    });
}

static BOOL readSelection(id<UITextInput> input, UITextRange *range, Selection *out) {
    UITextPosition *first = input.beginningOfDocument, *last = input.endOfDocument;
    if (!first || !last || !range.start || !range.end) return NO;
    out->length = [input offsetFromPosition:first toPosition:last];
    out->start = [input offsetFromPosition:first toPosition:range.start];
    out->end = [input offsetFromPosition:first toPosition:range.end];
    return out->length != NSNotFound && out->start >= 0 && out->start <= out->end &&
        out->end <= out->length && range.isEmpty == (out->start == out->end);
}

static BOOL sameSelection(Selection a, Selection b) {
    return a.start == b.start && a.end == b.end && a.length == b.length;
}

static BOOL stillCurrent(UIView<UITextInput> *input, Selection expected, AppsimEditGuard current) {
    Selection actual;
    return editor == input && window && input.window == window && input.isFirstResponder &&
        !input.markedTextRange && readSelection(input, input.selectedTextRange, &actual) &&
        sameSelection(actual, expected) && current() && editor == input;
}

// Some editors report a natural base direction and return storage-order
// endpoints for both Latin and right-to-left text. Use the same visual
// step as ordinary arrows to identify the leading edge when unambiguous.
static BOOL useStart(id<UITextInput> input, UITextRange *range, UITextLayoutDirection direction) {
    UITextPosition *left = [input positionFromPosition:range.start inDirection:UITextLayoutDirectionLeft offset:1];
    UITextPosition *right = [input positionFromPosition:range.start inDirection:UITextLayoutDirectionRight offset:1];
    BOOL leftInward = left && [input comparePosition:range.start toPosition:left] == NSOrderedAscending;
    BOOL rightInward = right && [input comparePosition:range.start toPosition:right] == NSOrderedAscending;
    if (leftInward != rightInward) return (direction == UITextLayoutDirectionLeft) != leftInward;
    UITextPosition *edge = [input positionWithinRange:range farthestInDirection:direction];
    if (edge) {
        if ([input comparePosition:edge toPosition:range.start] == NSOrderedSame) return YES;
        if ([input comparePosition:edge toPosition:range.end] == NSOrderedSame) return NO;
    }
    BOOL rtl = [input baseWritingDirectionForPosition:range.start
                                         inDirection:UITextStorageDirectionForward] == NSWritingDirectionRightToLeft;
    return (direction == UITextLayoutDirectionLeft) != rtl;
}

UITextPosition *appsim_selection_edge(id<UITextInput> input, UITextRange *range,
                                       UITextLayoutDirection direction) {
    return useStart(input, range, direction) ? range.start : range.end;
}

// A visual step may cross a bidirectional run, or land inside one composed
// character. Use the tokenizer to snap outwards, without advancing by a
// guessed number of storage units. Returning the original position is a
// successful no-op at a document boundary.
UITextPosition *appsim_adjacent_character(id<UITextInput> input, UITextPosition *origin,
                                           UITextLayoutDirection direction) {
    UITextPosition *visual = [input positionFromPosition:origin inDirection:direction offset:1];
    NSComparisonResult order = visual ? [input comparePosition:origin toPosition:visual] : NSOrderedSame;
    // A stationary result is the editor's visual boundary, even if the
    // base direction is natural. Guessing storage order here can move the
    // caret back into a right-to-left line on repeated key presses.
    if (order == NSOrderedSame) {
        if (visual) return origin;
        UITextPosition *start = input.beginningOfDocument, *end = input.endOfDocument;
        if ((start && [input comparePosition:origin toPosition:start] == NSOrderedSame) ||
            (end && [input comparePosition:origin toPosition:end] == NSOrderedSame)) return origin;
        return nil;
    }
    BOOL backward = order == NSOrderedDescending;
    // Start from the known caret, not a possible mid-surrogate destination.
    UITextStorageDirection storage = backward ? UITextStorageDirectionBackward : UITextStorageDirectionForward;
    UITextRange *unit = [input.tokenizer rangeEnclosingPosition:origin
                                              withGranularity:UITextGranularityCharacter
                                                  inDirection:storage];
    // On the desktop runtime a forward query at a single-unit character
    // can yield no range even when the visual move is valid. Ask for the
    // character ending at that destination. Its endpoints must match the
    // exact requested step, including any composed code points.
    if ((!unit || unit.isEmpty) && order == NSOrderedAscending) {
        unit = [input.tokenizer rangeEnclosingPosition:visual withGranularity:UITextGranularityCharacter
                                           inDirection:UITextStorageDirectionBackward];
        if (!unit || [input comparePosition:unit.start toPosition:origin] != NSOrderedSame ||
            [input comparePosition:unit.end toPosition:visual] != NSOrderedSame) return nil;
    }
    UITextPosition *edge = backward ? unit.start : unit.end;
    if (!edge || unit.isEmpty) return nil;
    if ([input comparePosition:edge toPosition:visual] == order) {
        // A visual step across runs may land beyond the adjacent logical
        // character. Verify that landing position against its own unit.
        storage = backward ? UITextStorageDirectionForward : UITextStorageDirectionBackward;
        unit = [input.tokenizer rangeEnclosingPosition:visual withGranularity:UITextGranularityCharacter
                                           inDirection:storage];
        edge = backward ? unit.start : unit.end;
    }
    if (!edge || unit.isEmpty ||
        [input comparePosition:origin toPosition:edge] != (backward ? NSOrderedDescending : NSOrderedAscending))
        return nil;
    return edge;
}

static NSString *changeSelection(UIView<UITextInput> *input, UITextLayoutDirection direction,
                                 BOOL extend, AppsimEditGuard current) {
    if (!current || !current() || !input.window || !input.isFirstResponder) return @"input_failed";
    if (input.markedTextRange) return @"conflict";
    if ([input isKindOfClass:UITextView.class] && ![(UITextView *)input isSelectable]) return @"unsupported";
    BOOL continuing = extend && editor == input && window == input.window;
    editor = input;
    window = input.window;
    UITextRange *range = input.selectedTextRange;
    Selection before;
    if (!readSelection(input, range, &before))
        return editor == input && current() ? @"unsupported" : @"input_failed";
    BOOL start = !range.isEmpty && (continuing && sameSelection(before, previous)
        ? activeStart : useStart(input, range, direction));
    UITextPosition *anchor = start ? range.end : range.start;
    UITextPosition *tip = start ? range.start : range.end;
    // An unmodified arrow collapses a selection without taking another step.
    if (extend || range.isEmpty) tip = appsim_adjacent_character(input, tip, direction);
    if (!stillCurrent(input, before, current)) return @"input_failed";
    if (!tip) return @"unsupported";
    if (!extend) anchor = tip;
    BOOL newStart = [input comparePosition:tip toPosition:anchor] == NSOrderedAscending;
    UITextPosition *lower = newStart ? tip : anchor, *upper = newStart ? anchor : tip;
    UITextRange *target = [input textRangeFromPosition:lower toPosition:upper];
    Selection desired;
    if (!readSelection(input, target, &desired) ||
        [input comparePosition:target.start toPosition:lower] != NSOrderedSame ||
        [input comparePosition:target.end toPosition:upper] != NSOrderedSame)
        return stillCurrent(input, before, current) ? @"unsupported" : @"input_failed";
    if (desired.length != before.length || !stillCurrent(input, before, current)) return @"input_failed";
    if (!sameSelection(before, desired)) {
        input.selectedTextRange = target;
        // A setter can reject the range, edit or transfer focus. Never
        // restore it or submit another operation to the new responder.
        if (!stillCurrent(input, desired, current)) return @"input_failed";
    }
    if (!extend || desired.start == desired.end) {
        appsim_forget_selection();
    } else {
        previous = desired;
        activeStart = newStart;
    }
    return nil;
}

NSString *appsim_move_selection(id<UIKeyInput> field, NSString *key, AppsimEditGuard current) {
    if (!NSThread.isMainThread) return @"input_failed";
    NSString *error = @"input_failed";
    @try {
        BOOL left = [key isEqual:@"move_left"] || [key isEqual:@"select_left"];
        if (!left && ![key isEqual:@"move_right"] && ![key isEqual:@"select_right"])
            return @"invalid_request";
        if (![field isKindOfClass:UITextField.class] && ![field isKindOfClass:UITextView.class])
            return @"unsupported";
        observeEditor();
        error = changeSelection((id)field, left ? UITextLayoutDirectionLeft : UITextLayoutDirectionRight,
                                [key hasPrefix:@"select_"], current);
        return error;
    } @finally {
        if (error) appsim_forget_selection();
    }
}
