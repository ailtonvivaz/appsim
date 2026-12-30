#import <UIKit/UIKit.h>

@interface Editors : UIViewController <UITextFieldDelegate, UITextViewDelegate>
@end

@implementation Editors {
    UITextField *_search, *_plain, *_secret, *_ascii;
    UITextView *_notes;
    UILabel *_title, *_caption, *_metrics, *_summary;
    NSUInteger _returns, _submits, _breaks, _edits;
}

- (UILabel *)label:(NSString *)title size:(CGFloat)size {
    UILabel *label = [UILabel new];
    label.text = title;
    label.font = [UIFont systemFontOfSize:size weight:UIFontWeightMedium];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = .75;
    [self.view addSubview:label];
    return label;
}

- (UITextField *)field:(NSString *)identifier title:(NSString *)title {
    UITextField *field = [UITextField new];
    field.accessibilityIdentifier = identifier;
    field.accessibilityLabel = title;
    field.placeholder = title;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.spellCheckingType = UITextSpellCheckingTypeNo;
    field.delegate = self;
    [field addTarget:self action:@selector(edited) forControlEvents:UIControlEventEditingChanged];
    [field addTarget:self action:@selector(submitted) forControlEvents:UIControlEventEditingDidEndOnExit];
    [self.view addSubview:field];
    return field;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _title = [self label:@"Keyboard traits" size:24];
    _search = [self field:@"search" title:@"Search"];
    _search.returnKeyType = UIReturnKeySearch;
    _search.enablesReturnKeyAutomatically = YES;
    _caption = [self label:@"Notes" size:16];
    _notes = [UITextView new];
    _notes.isAccessibilityElement = YES;
    _notes.accessibilityIdentifier = @"notes";
    _notes.accessibilityLabel = @"Notes";
    _notes.font = [UIFont systemFontOfSize:17];
    _notes.layer.cornerRadius = 9;
    _notes.backgroundColor = UIColor.systemBackgroundColor;
    _notes.textContainerInset = UIEdgeInsetsMake(10, 4, 10, 4);
    _notes.autocapitalizationType = UITextAutocapitalizationTypeSentences;
    _notes.autocorrectionType = UITextAutocorrectionTypeNo;
    _notes.spellCheckingType = UITextSpellCheckingTypeNo;
    _notes.enablesReturnKeyAutomatically = YES;
    _notes.delegate = self;
    [self.view addSubview:_notes];
    _plain = [self field:@"plain" title:@"Manual shift"];
    _secret = [self field:@"secret" title:@"Secure"];
    _secret.secureTextEntry = YES;
    _secret.enablesReturnKeyAutomatically = YES;
    _ascii = [self field:@"ascii" title:@"ASCII"];
    _ascii.keyboardType = UIKeyboardTypeASCIICapable;
    _metrics = [self label:@"" size:16];
    _metrics.accessibilityIdentifier = @"metrics";
    _summary = [self label:@"" size:15];
    _summary.textColor = UIColor.secondaryLabelColor;
    [self refresh];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = CGRectInset(self.view.safeAreaLayoutGuide.layoutFrame, 16, 8);
    if (CGRectIsEmpty(area)) return;
    CGFloat x = area.origin.x, y = area.origin.y, w = area.size.width;
    BOOL wide = w > area.size.height;
    _title.frame = CGRectMake(x, y, wide ? 182 : w, 32);
    if (wide) {
        CGFloat pitch = floor((w + 10) / 3);
        _metrics.frame = CGRectMake(x + 188, y, w - 188, 32);
        _search.frame = CGRectMake(x, y + 40, pitch - 10, 44);
        _plain.frame = CGRectMake(x + pitch, y + 40, pitch - 10, 44);
        _secret.frame = CGRectMake(x, y + 92, pitch - 10, 44);
        _ascii.frame = CGRectMake(x + pitch, y + 92, pitch - 10, 44);
        _caption.frame = CGRectMake(x + pitch * 2, y + 40, pitch - 10, 22);
        _notes.frame = CGRectMake(x + pitch * 2, y + 66, pitch - 10, 70);
        _summary.frame = CGRectMake(x, y + 136, w, 22);
    } else {
        CGFloat pitch = floor((w + 10) / 2);
        _search.frame = CGRectMake(x, y + 44, w, 44);
        _caption.frame = CGRectMake(x, y + 100, w, 22);
        _notes.frame = CGRectMake(x, y + 128, w, 88);
        _plain.frame = CGRectMake(x, y + 228, w, 44);
        _secret.frame = CGRectMake(x, y + 284, pitch - 10, 44);
        _ascii.frame = CGRectMake(x + pitch, y + 284, pitch - 10, 44);
        _metrics.frame = CGRectMake(x, y + 340, w, 28);
        _summary.frame = CGRectMake(x, y + 368, w, 26);
    }
}

- (void)refresh {
    NSString *focus = @"none", *text = nil;
    NSInteger length = 0;
    for (UITextField *field in @[_search, _plain, _secret, _ascii]) {
        if (!field.isFirstResponder) continue;
        focus = field.accessibilityIdentifier;
        // Measure secure documents through positions without reading their contents.
        length = [field offsetFromPosition:field.beginningOfDocument toPosition:field.endOfDocument];
        if (!field.secureTextEntry) text = field.text ?: @"";
        break;
    }
    if (_notes.isFirstResponder) {
        focus = _notes.accessibilityIdentifier;
        text = _notes.text ?: @"";
        length = text.length;
    }
    NSMutableDictionary *report = [@{
        @"focus": focus, @"length": @(length), @"edits": @(_edits),
        @"returns": @(_returns), @"submits": @(_submits), @"breaks": @(_breaks)
    } mutableCopy];
    if (text) report[@"text"] = text;
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:nil];
    _metrics.text = [NSString stringWithFormat:@"%@   ·   Length %ld   ·   Edits %lu",
        focus.capitalizedString, (long)length, (unsigned long)_edits];
    _metrics.accessibilityValue = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    _summary.text = [NSString stringWithFormat:@"Returns %lu   ·   Submits %lu   ·   Breaks %lu",
        (unsigned long)_returns, (unsigned long)_submits, (unsigned long)_breaks];
}

- (void)edited { _edits++; [self refresh]; }
- (void)submitted { _submits++; [self refresh]; }
- (void)textFieldDidBeginEditing:(UITextField *)field { [self refresh]; }
- (void)textFieldDidEndEditing:(UITextField *)field { [self refresh]; }
- (BOOL)textFieldShouldReturn:(UITextField *)field {
    _returns++;
    [self refresh];
    return YES;
}

- (void)textViewDidBeginEditing:(UITextView *)view { [self refresh]; }
- (void)textViewDidEndEditing:(UITextView *)view { [self refresh]; }
- (void)textViewDidChange:(UITextView *)view { [self edited]; }
- (BOOL)textView:(UITextView *)view shouldChangeTextInRange:(NSRange)range replacementText:(NSString *)text {
    if ([text isEqualToString:@"\n"]) {
        _breaks++;
        [self refresh];
    }
    return YES;
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [Editors new];
    [self.window makeKeyAndVisible];
}
@end

@interface EditorsApp : UIResponder <UIApplicationDelegate>
@end
@implementation EditorsApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(EditorsApp.class));
    }
}
