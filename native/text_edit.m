#import "phone_keyboard.h"
#import "simulation.h"
#import "text_selection.h"

// A fill or paste carries a single replacement, never key commands. Only multiline
// editors may receive LF. Preserve all other accepted text verbatim.
BOOL appsim_valid_replacement(NSString *text, NSUInteger limit) {
    if (![text isKindOfClass:NSString.class] || text.length > limit ||
        ![text canBeConvertedToEncoding:NSUTF8StringEncoding] ||
        [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > limit) return NO;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if ((c < 0x20 && c != '\n') || (c >= 0x7f && c <= 0x9f) ||
            c == 0x2028 || c == 0x2029) return NO;
    }
    return YES;
}

// UIKit's public key insertion and deletion paths can change the document
// without asking the field delegate. Propose the same UTF-16 range once,
// then leave the accepted edit and all resulting notifications to UIKit.
typedef struct {
    NSRange selection;
    NSInteger length;
    BOOL composing;
} EditorPosition;

static BOOL position(id<UITextInput> input, EditorPosition *out) {
    UITextPosition *start = input.beginningOfDocument, *end = input.endOfDocument;
    UITextRange *range = input.selectedTextRange;
    UITextPosition *first = range.start, *last = range.end;
    if (!start || !end || !first || !last) return NO;
    NSInteger length = [input offsetFromPosition:start toPosition:end];
    NSInteger lower = [input offsetFromPosition:start toPosition:first];
    NSInteger upper = [input offsetFromPosition:start toPosition:last];
    if (lower < 0 || upper < lower || upper > length || length == NSNotFound ||
        range.isEmpty != (lower == upper)) return NO;
    out->length = length;
    out->selection = NSMakeRange(lower, upper - lower);
    out->composing = input.markedTextRange != nil;
    return YES;
}

// Backspace at a caret proposes the preceding character. Stepping back by
// one UTF-16 unit would split emoji and combining sequences. At the start
// of the document an empty delete still belongs to the input subclass.
static BOOL deletion(id<UITextInput> input, NSRange *range) {
    if (range->length || !range->location) return YES;
    UITextPosition *caret = input.selectedTextRange.start;
    if (!caret) return NO;
    UITextRange *previous = [input.tokenizer rangeEnclosingPosition:caret
                                                   withGranularity:UITextGranularityCharacter
                                                       inDirection:UITextStorageDirectionBackward];
    if (!previous || previous.isEmpty ||
        [input comparePosition:previous.end toPosition:caret] != NSOrderedSame) return NO;
    NSInteger length = [input offsetFromPosition:previous.start toPosition:previous.end];
    if (length <= 0 || (NSUInteger)length > range->location) return NO;
    range->location -= length;
    range->length = length;
    return YES;
}

static BOOL allows(UIView<UITextInput> *editor, NSRange range, NSString *replacement) {
    NSArray *ranges = @[[NSValue valueWithRange:range]];
    if ([editor isKindOfClass:UITextField.class]) {
        UITextField *field = (UITextField *)editor;
        id<UITextFieldDelegate> delegate = field.delegate;
        if ([delegate respondsToSelector:@selector(textField:shouldChangeCharactersInRanges:replacementString:)])
            return [delegate textField:field shouldChangeCharactersInRanges:ranges replacementString:replacement];
        if ([delegate respondsToSelector:@selector(textField:shouldChangeCharactersInRange:replacementString:)])
            return [delegate textField:field shouldChangeCharactersInRange:range replacementString:replacement];
    } else {
        UITextView *view = (UITextView *)editor;
        id<UITextViewDelegate> delegate = view.delegate;
        if ([delegate respondsToSelector:@selector(textView:shouldChangeTextInRanges:replacementText:)])
            return [delegate textView:view shouldChangeTextInRanges:ranges replacementText:replacement];
        if ([delegate respondsToSelector:@selector(textView:shouldChangeTextInRange:replacementText:)])
            return [delegate textView:view shouldChangeTextInRange:range replacementText:replacement];
    }
    return YES;
}

static NSString *applyEdit(id<UIKeyInput> field, NSString *replacement,
                           AppsimEditGuard current, dispatch_block_t apply) {
    appsim_forget_selection();
    if ([field isKindOfClass:UITextField.class] || [field isKindOfClass:UITextView.class]) {
        UIView<UITextInput> *editor = (id)field;
        UIWindow *window = editor.window;
        EditorPosition before, after;
        if (!window || !position(editor, &before)) return @"input_failed";
        NSRange range = before.selection;
        if (!replacement.length && !deletion(editor, &range)) return @"input_failed";
        if (!current()) return @"input_failed";
        // A veto can include the app's own formatting and a change of focus.
        // Do not restore the old range or send another edit in either case.
        if ((replacement.length || range.length) && !allows(editor, range, replacement)) return nil;
        if (!editor.isFirstResponder || editor.window != window ||
            ([editor respondsToSelector:@selector(isEditable)] && !editor.isEditable) ||
            ([editor isKindOfClass:UIControl.class] && ![(UIControl *)editor isEnabled]) ||
            !position(editor, &after) || before.length != after.length ||
            before.composing != after.composing || !NSEqualRanges(before.selection, after.selection))
            return @"input_failed";
    }
    if (!current()) return @"input_failed";
    apply();
    return nil;
}

NSString *appsim_keyboard_commit(id<UIKeyInput> field, NSString *replacement, AppsimEditGuard current) {
    return applyEdit(field, replacement, current, ^{
        if (replacement.length) [field insertText:replacement];
        else [field deleteBackward];
    });
}

static BOOL sameSelection(UIView<UITextInput> *editor, EditorPosition before, NSString *text) {
    EditorPosition now;
    if (editor.isSecureTextEntry || !position(editor, &now) || now.composing ||
        now.length != before.length || !NSEqualRanges(now.selection, before.selection)) return NO;
    NSString *selection = [editor textInRange:editor.selectedTextRange];
    return [selection isEqualToString:text];
}

// No responder-chain action or system paste service. Only the verified
// in-memory board can supply or receive plain text. Receipts omit it.
NSString *appsim_clipboard_key(id<UIKeyInput> field, NSString *key, AppsimEditGuard current) {
    if (![field isKindOfClass:UITextField.class] && ![field isKindOfClass:UITextView.class])
        return @"unsupported";
    UIView<UITextInput> *editor = (id)field;
    if (editor.markedTextRange) return @"conflict";
    BOOL paste = [key isEqual:@"paste"];
    if (!paste && editor.isSecureTextEntry) return @"unsupported";
    UIPasteboard *board = appsim_local_board();
    if (!board) return @"unsupported";
    if (paste) {
        NSString *text = [board.string copy];
        if (!text.length) return nil;
        if (text.length > AppsimClipboardLimit ||
            [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > AppsimClipboardLimit) return @"clipboard_oversize";
        if (!appsim_valid_replacement(text, AppsimClipboardLimit) ||
            ([field isKindOfClass:UITextField.class] && [text containsString:@"\n"])) return @"invalid_request";
        return appsim_keyboard_commit(field, text, ^BOOL{ return !editor.markedTextRange && current(); });
    }
    EditorPosition before;
    if (!position(editor, &before)) return @"input_failed";
    if (!before.selection.length) return nil;
    // Bound the UTF-16 range before asking UIKit to materialize any text.
    if (before.selection.length > AppsimClipboardLimit) return @"clipboard_oversize";
    NSString *selected = [[editor textInRange:editor.selectedTextRange] copy];
    if (!selected || selected.length != before.selection.length ||
        ![selected canBeConvertedToEncoding:NSUTF8StringEncoding]) return @"unsupported";
    if ([selected lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > AppsimClipboardLimit) return @"clipboard_oversize";
    if (!current() || !sameSelection(editor, before, selected)) return @"input_failed";
    if ([key isEqual:@"cut"]) {
        // Offer the deletion first. If the delegate vetoes it or changes the
        // selected text, it must not replace the prior clipboard contents.
        NSInteger version = board.changeCount;
        __block BOOL applied = NO;
        NSString *error = applyEdit(field, @"", ^BOOL{
            return current() && sameSelection(editor, before, selected) && board.changeCount == version;
        }, ^{
            // Smart deletion can absorb adjacent whitespace on a word
            // boundary. Remove precisely the text offered to the delegate.
            [editor replaceRange:editor.selectedTextRange withText:@""];
            applied = YES;
        });
        if (error || !applied) return error;
        if (board.changeCount != version || editor.isSecureTextEntry) return @"input_failed";
    }
    if (appsim_local_board() != board) return @"input_failed";
    board.string = selected;
    return nil;
}

// A held key may continue only while each proposal shortens the document.
// Stop on veto, reformatting without progress, focus changes or composition.
// A single explicit backspace still reaches custom empty-input handlers.
BOOL appsim_keyboard_repeat_delete(UIView<UITextInput> *field, AppsimEditGuard current) {
    EditorPosition before, after;
    if (!current() || !position(field, &before) || before.composing ||
        (!before.selection.location && !before.selection.length)) return NO;
    if (appsim_keyboard_commit(field, @"", current) || !current()) return NO;
    return position(field, &after) && !after.composing && after.length < before.length &&
        after.selection.location <= before.selection.location &&
        (after.selection.location || after.selection.length);
}
