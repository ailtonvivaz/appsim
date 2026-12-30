#import <UIKit/UIKit.h>

// Count actual input calls separately from accepted edits. An app may
// intercept a selection before UIKit receives the replacement.
@interface ProbeField : UITextField
@property(nonatomic) NSUInteger inserts, deletes, replacements;
@property(nonatomic, weak) UITextField *redirect;
@property(nonatomic) BOOL collapse;
@end

@implementation ProbeField
- (void)insertText:(NSString *)text {
    self.inserts++;
    [super insertText:text];
}
- (void)deleteBackward {
    self.deletes++;
    [super deleteBackward];
}
- (void)replaceRange:(UITextRange *)range withText:(NSString *)text {
    self.replacements++;
    [super replaceRange:range withText:text];
}
- (void)setSelectedTextRange:(UITextRange *)range {
    UITextField *redirect = nil;
    if ((self.redirect || self.collapse) && range && !range.isEmpty &&
        [self comparePosition:range.start toPosition:self.beginningOfDocument] == NSOrderedSame &&
        [self comparePosition:range.end toPosition:self.endOfDocument] == NSOrderedSame) {
        redirect = self.redirect;
        self.redirect = nil;
        if (self.collapse) {
            self.collapse = NO;
            range = [self textRangeFromPosition:range.start toPosition:range.start];
        }
    }
    [super setSelectedTextRange:range];
    [redirect becomeFirstResponder];
}
@end

@interface ProbeTextView : UITextView
@property(nonatomic) NSUInteger inserts, deletes, replacements;
@end

@implementation ProbeTextView
- (void)insertText:(NSString *)text {
    self.inserts++;
    [super insertText:text];
}
- (void)deleteBackward {
    self.deletes++;
    [super deleteBackward];
}
- (void)replaceRange:(UITextRange *)range withText:(NSString *)text {
    self.replacements++;
    [super replaceRange:range withText:text];
}
@end

// A responder with no document or selection API. It accepts ordinary keys.
@interface TokenInput : UILabel <UIKeyInput>
@property(nonatomic) NSUInteger events;
@property(nonatomic) UIKeyboardType keyboardType;
@property(nonatomic) UIKeyboardAppearance keyboardAppearance;
@property(nonatomic) UIReturnKeyType returnKeyType;
@property(nonatomic) UITextAutocapitalizationType autocapitalizationType;
@property(nonatomic, getter=isSecureTextEntry) BOOL secureTextEntry;
@end

@implementation TokenInput
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }
- (void)insertText:(NSString *)text { self.events++; }
- (void)deleteBackward { self.events++; }
@end

@interface Metrics : UILabel
@property(nonatomic, copy) NSString *(^snapshot)(void);
@end

@implementation Metrics
- (NSString *)accessibilityValue { return self.snapshot ? self.snapshot() : nil; }
@end

@interface FillScreen : UIViewController <UITextFieldDelegate, UITextViewDelegate>
@end

@implementation FillScreen {
    ProbeField *_source, *_receiver;
    ProbeTextView *_notes;
    TokenInput *_tokens;
    Metrics *_metrics;
    NSString *_mode;
    NSUInteger _checks, _changes;
    NSRange _lastRange;
    NSString *_proposal;
}

- (ProbeField *)field:(NSString *)name x:(CGFloat)x {
    ProbeField *field = [[ProbeField alloc] initWithFrame:CGRectMake(x, 108, 164, 44)];
    field.accessibilityIdentifier = name;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.spellCheckingType = UITextSpellCheckingTypeNo;
    [self.view addSubview:field];
    return field;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(22, 66, 344, 38)];
    title.text = @"Editing behavior";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle1];
    [self.view addSubview:title];
    _source = [self field:@"source" x:22];
    _source.delegate = self;
    [_source addTarget:self action:@selector(changed) forControlEvents:UIControlEventEditingChanged];
    _receiver = [self field:@"receiver" x:198];
    _receiver.text = @"Anchor";
    _notes = [[ProbeTextView alloc] initWithFrame:CGRectMake(22, 158, 340, 58)];
    _notes.isAccessibilityElement = YES;
    _notes.accessibilityIdentifier = @"notes";
    _notes.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _notes.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _notes.autocorrectionType = UITextAutocorrectionTypeNo;
    _notes.spellCheckingType = UITextSpellCheckingTypeNo;
    _notes.layer.cornerRadius = 8;
    _notes.text = @"Notes";
    _notes.delegate = self;
    [self.view addSubview:_notes];
    NSArray *options = @[@[@"partial", @"Select"], @[@"veto", @"Veto"], @[@"format", @"Format"],
                         @[@"compose", @"Mark"], @[@"commit", @"Commit"], @[@"generic", @"Tokens"],
                         @[@"redirect", @"On select"], @[@"advance", @"On edit"], @[@"collapse", @"Collapse"],
                         @[@"check_focus", @"On check"], @[@"check_range", @"Trim range"],
                         @[@"lines", @"Multiline"], @[@"veto_lines", @"Veto lines"]];
    NSUInteger index = 0;
    for (NSArray *option in options) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(22 + (index % 3) * 116, 224 + (index / 3) * 49, 108, 44);
        button.accessibilityIdentifier = option[0];
        UIButtonConfiguration *style = UIButtonConfiguration.tintedButtonConfiguration;
        style.title = option[1];
        style.buttonSize = UIButtonConfigurationSizeSmall;
        button.configuration = style;
        [button addTarget:self action:@selector(prepare:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
        index++;
    }
    _tokens = [[TokenInput alloc] initWithFrame:CGRectMake(150, 424, 212, 36)];
    _tokens.text = @"Token editor";
    _tokens.userInteractionEnabled = YES;
    _tokens.accessibilityIdentifier = @"tokens";
    [self.view addSubview:_tokens];
    _metrics = [[Metrics alloc] initWithFrame:CGRectMake(22, 472, 340, 32)];
    _metrics.accessibilityIdentifier = @"metrics";
    _metrics.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightMedium];
    __weak FillScreen *screen = self;
    _metrics.snapshot = ^NSString *{ return [screen snapshot]; };
    [self.view addSubview:_metrics];
    _source.text = @"a📦b";
    [self resetCounts];
}

- (void)resetCounts {
    _checks = _changes = _tokens.events = 0;
    _source.inserts = _source.deletes = _receiver.inserts = _receiver.deletes = 0;
    _notes.inserts = _notes.deletes = 0;
    _source.replacements = _receiver.replacements = _notes.replacements = 0;
    _lastRange = NSMakeRange(0, 0);
    _proposal = nil;
    [self showCounts];
}

- (void)prepare:(UIButton *)sender {
    _mode = sender.accessibilityIdentifier;
    _source.redirect = nil;
    _source.collapse = NO;
    if ([_mode isEqual:@"generic"]) {
        [_tokens becomeFirstResponder];
    } else if ([_mode isEqual:@"lines"] || [_mode isEqual:@"veto_lines"]) {
        [_notes becomeFirstResponder];
        _notes.text = @"one\ntwo";
        _notes.selectedRange = NSMakeRange(1, 2);
    } else if ([_mode isEqual:@"commit"]) {
        [_source unmarkText];
    } else {
        [_source becomeFirstResponder];
        [_source unmarkText];
        _source.text = @"a📦b";
        UITextPosition *begin = _source.beginningOfDocument;
        UITextPosition *from = [_source positionFromPosition:begin offset:1];
        UITextPosition *to = [_source positionFromPosition:begin offset:3];
        _source.selectedTextRange = [_source textRangeFromPosition:from toPosition:to];
        if ([_mode isEqual:@"compose"]) [_source setMarkedText:@"かな" selectedRange:NSMakeRange(2, 0)];
        if ([_mode isEqual:@"redirect"]) _source.redirect = _receiver;
        _source.collapse = [_mode isEqual:@"collapse"];
    }
    [self resetCounts];
}

- (void)record:(NSRange)range replacement:(NSString *)text {
    _checks++;
    _lastRange = range;
    _proposal = [text copy];
    [self showCounts];
}

// Expose both forms. A single-range delegate on the field tests fallback.
// The multiline delegate must receive exactly one modern proposal.
- (BOOL)textView:(UITextView *)view shouldChangeTextInRanges:(NSArray<NSValue *> *)ranges
 replacementText:(NSString *)text {
    if (ranges.count != 1) return NO;
    [self record:ranges.firstObject.rangeValue replacement:text];
    return ![_mode isEqual:@"veto_lines"];
}

- (BOOL)textView:(UITextView *)view shouldChangeTextInRange:(NSRange)range
 replacementText:(NSString *)text {
    [self record:range replacement:@"legacy"];
    return NO;
}

- (void)textViewDidChange:(UITextView *)view {
    _changes++;
    [self showCounts];
}

- (BOOL)textField:(UITextField *)field shouldChangeCharactersInRange:(NSRange)range
 replacementString:(NSString *)text {
    [self record:range replacement:text];
    if ([_mode isEqual:@"check_focus"]) {
        [_receiver becomeFirstResponder];
    } else if ([_mode isEqual:@"check_range"]) {
        UITextPosition *start = field.beginningOfDocument;
        field.selectedTextRange = [field textRangeFromPosition:start toPosition:start];
    } else if ([_mode isEqual:@"format"]) {
        // Apply one app-owned edit instead of accepting UIKit's replacement.
        field.text = [NSString stringWithFormat:@"[%@]", text.uppercaseString];
        [field sendActionsForControlEvents:UIControlEventEditingChanged];
        return NO;
    }
    return ![_mode isEqual:@"veto"];
}

- (void)changed {
    _changes++;
    [self showCounts];
    if ([_mode isEqual:@"advance"]) [_receiver becomeFirstResponder];
}

- (void)showCounts {
    _metrics.text = [NSString stringWithFormat:@"Proposed %lu   Accepted %lu",
                     (unsigned long)_checks, (unsigned long)_changes];
}

- (NSString *)snapshot {
    BOOL multiline = _notes.isFirstResponder;
    id<UITextInput> editor = multiline ? (id)_notes : _source;
    NSString *content = multiline ? _notes.text : _source.text;
    UITextRange *selected = editor.selectedTextRange;
    NSInteger start = selected ? [editor offsetFromPosition:editor.beginningOfDocument
                                                toPosition:selected.start] : -1;
    NSInteger length = selected ? [editor offsetFromPosition:selected.start toPosition:selected.end] : -1;
    NSString *focus = _source.isFirstResponder ? @"source" : _receiver.isFirstResponder ? @"receiver" :
        multiline ? @"notes" : _tokens.isFirstResponder ? @"tokens" : @"none";
    NSDictionary *report = @{
        @"focus": focus, @"marked": @(editor.markedTextRange != nil),
        @"selection": @[@(start), @(length)], @"range": @[@(_lastRange.location), @(_lastRange.length)],
        @"replacements": @(_source.replacements + _notes.replacements),
        @"inserts": @(_source.inserts + _notes.inserts), @"deletes": @(_source.deletes + _notes.deletes),
        @"checks": @(_checks), @"changes": @(_changes), @"length": @(content.length),
        @"proposal": _proposal ?: NSNull.null, @"content": content ?: @"",
        @"receiverEvents": @(_receiver.inserts + _receiver.deletes + _receiver.replacements), @"tokenEvents": @(_tokens.events)
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:NULL];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [FillScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface FillApp : UIResponder <UIApplicationDelegate>
@end
@implementation FillApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(FillApp.class));
    }
}
