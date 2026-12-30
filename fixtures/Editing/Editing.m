#import <UIKit/UIKit.h>

@interface EditingScreen : UIViewController <UITextFieldDelegate, UITextViewDelegate>
@end

@implementation EditingScreen {
    UITextField *_mask, *_veto;
    UILabel *_echo, *_callbacks;
    NSInteger _returns, _submits;
}

- (UITextField *)field:(NSString *)name x:(CGFloat)x y:(CGFloat)y {
    UITextField *field = [[UITextField alloc] initWithFrame:CGRectMake(x, y, 162, 44)];
    field.accessibilityIdentifier = name;
    field.placeholder = name.capitalizedString;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.spellCheckingType = UITextSpellCheckingTypeNo;
    field.smartDashesType = UITextSmartDashesTypeNo;
    field.returnKeyType = UIReturnKeyDone;
    field.delegate = self;
    [field addTarget:self action:@selector(changed:) forControlEvents:UIControlEventEditingChanged];
    [field addTarget:self action:@selector(submitted:) forControlEvents:UIControlEventEditingDidEndOnExit];
    [self.view addSubview:field];
    return field;
}

- (UILabel *)status:(NSString *)name y:(CGFloat)y {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(20, y, 336, 34)];
    label.accessibilityIdentifier = name;
    label.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:label];
    return label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    [self field:@"prefilled" x:20 y:82].text = @"Previous value";
    _veto = [self field:@"veto" x:194 y:82];
    [self field:@"name" x:20 y:138].autocapitalizationType = UITextAutocapitalizationTypeWords;
    _mask = [self field:@"mask" x:194 y:138];
    _mask.text = @"123-456";
    [self field:@"secret" x:20 y:194].secureTextEntry = YES;
    [self field:@"decimal" x:194 y:194].keyboardType = UIKeyboardTypeDecimalPad;

    UITextView *notes = [[UITextView alloc] initWithFrame:CGRectMake(20, 252, 336, 90)];
    notes.isAccessibilityElement = YES;
    notes.accessibilityIdentifier = @"notes";
    notes.backgroundColor = UIColor.secondarySystemBackgroundColor;
    notes.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    notes.autocapitalizationType = UITextAutocapitalizationTypeNone;
    notes.autocorrectionType = UITextAutocorrectionTypeNo;
    notes.delegate = self;
    [self.view addSubview:notes];
    _echo = [self status:@"echo" y:356];
    _echo.text = @"unchanged";
    _callbacks = [self status:@"callbacks" y:394];
    [self showCallbacks];
}

- (void)changed:(UITextField *)field {
    if (field.secureTextEntry) {
        _echo.text = [NSString stringWithFormat:@"private %lu", (unsigned long)field.text.length];
        return;
    }
    if (field == _mask) {
        // Format every change, just like an application-owned input mask.
        NSArray *parts = [field.text componentsSeparatedByCharactersInSet:
                          NSCharacterSet.decimalDigitCharacterSet.invertedSet];
        NSMutableString *digits = [parts componentsJoinedByString:@""].mutableCopy;
        if (digits.length > 3) [digits insertString:@"-" atIndex:3];
        field.text = digits;
        UITextPosition *end = field.endOfDocument;
        field.selectedTextRange = [field textRangeFromPosition:end toPosition:end];
    }
    _echo.text = field.text.length ? field.text : @"empty";
}

- (void)textViewDidChange:(UITextView *)textView {
    _echo.text = textView.text.length
        ? [textView.text stringByReplacingOccurrencesOfString:@"\n" withString:@"↵"] : @"empty";
}

- (void)showCallbacks {
    _callbacks.text = [NSString stringWithFormat:@"returns %ld submits %ld", (long)_returns, (long)_submits];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    _returns++;
    [self showCallbacks];
    return textField != _veto;
}

- (void)submitted:(UITextField *)field {
    _submits++;
    [self showCallbacks];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [EditingScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface EditingApp : UIResponder <UIApplicationDelegate>
@end
@implementation EditingApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(EditingApp.class));
    }
}
