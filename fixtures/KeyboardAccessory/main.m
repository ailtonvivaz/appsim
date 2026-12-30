#import <UIKit/UIKit.h>

static NSArray *rect(CGRect frame) {
    return @[@(lround(frame.origin.x)), @(lround(frame.origin.y)),
             @(lround(frame.size.width)), @(lround(frame.size.height))];
}

@interface EditorBar : UIView
- (instancetype)initWithName:(NSString *)name height:(CGFloat)height color:(UIColor *)color
                       owner:(id)owner;
@end

@interface DraftScreen : UIViewController
- (void)close;
- (void)advance;
- (NSDictionary *)measurements;
@end

@implementation EditorBar {
    UIButton *_next, *_close;
}

- (UIButton *)button:(NSString *)name title:(NSString *)title owner:(id)owner action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.accessibilityIdentifier = name;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [button addTarget:owner action:action forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:button];
    return button;
}

- (instancetype)initWithName:(NSString *)name height:(CGFloat)height color:(UIColor *)color
                       owner:(id)owner {
    if ((self = [super initWithFrame:CGRectMake(0, 0, 320, height)])) {
        self.accessibilityIdentifier = name;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        self.backgroundColor = color;
        _next = [self button:@"next" title:@"Next" owner:owner action:@selector(advance)];
        _close = [self button:@"close" title:@"Close" owner:owner action:@selector(close)];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = self.bounds.size;
    CGFloat inset = size.width > 500 ? 72 : 16;
    _next.frame = CGRectMake(inset, 0, 88, size.height);
    _close.frame = CGRectMake(size.width - inset - 88, 0, 88, size.height);
}
@end

// Read the current UIKit state separately from the guide-constrained marker.
@interface GuideMarker : UIView
@property(nonatomic, weak) DraftScreen *screen;
@end
@implementation GuideMarker
- (NSString *)accessibilityValue {
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.screen.measurements
                                                    options:NSJSONWritingSortedKeys error:nil];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
@end

@implementation DraftScreen {
    UITextField *_amount, *_phone;
    UITextView *_notes;
    EditorBar *_amountBar, *_notesBar;
    UILabel *_actions;
    UIButton *_change;
    NSInteger _closed, _advanced, _shown, _hidden;
    CGRect _will, _did;
}

- (UITextField *)number:(NSString *)name title:(NSString *)title {
    UITextField *field = [UITextField new];
    field.accessibilityIdentifier = name;
    field.accessibilityLabel = title;
    field.placeholder = title;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.keyboardType = UIKeyboardTypeNumberPad;
    [self.view addSubview:field];
    return field;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _amount = [self number:@"amount" title:@"Amount"];
    _phone = [self number:@"phone" title:@"Phone"];
    _phone.keyboardType = UIKeyboardTypePhonePad;
    _notes = [UITextView new];
    _notes.accessibilityIdentifier = @"notes";
    _notes.accessibilityLabel = @"Notes";
    _notes.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _notes.autocorrectionType = UITextAutocorrectionTypeNo;
    _notes.font = [UIFont systemFontOfSize:17];
    _notes.backgroundColor = UIColor.systemBackgroundColor;
    _notes.layer.cornerRadius = 8;
    [self.view addSubview:_notes];
    _change = [UIButton buttonWithType:UIButtonTypeSystem];
    _change.accessibilityIdentifier = @"change";
    [_change setTitle:@"Change bar" forState:UIControlStateNormal];
    [_change addTarget:self action:@selector(changeBar) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_change];
    _actions = [UILabel new];
    _actions.accessibilityIdentifier = @"actions";
    _actions.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:_actions];
    [self updateActions];

    _amountBar = [[EditorBar alloc] initWithName:@"amount-bar" height:44
        color:[UIColor colorWithRed:24/255.0 green:96/255.0 blue:210/255.0 alpha:1] owner:self];
    _notesBar = [[EditorBar alloc] initWithName:@"notes-bar" height:48
        color:[UIColor colorWithRed:7/255.0 green:128/255.0 blue:108/255.0 alpha:1] owner:self];
    _amount.inputAccessoryView = _amountBar;
    _notes.inputAccessoryView = _notesBar;

    GuideMarker *probe = [GuideMarker new];
    probe.screen = self;
    probe.accessibilityIdentifier = @"report";
    probe.accessibilityLabel = @"Keyboard position";
    probe.isAccessibilityElement = YES;
    probe.userInteractionEnabled = NO;
    probe.backgroundColor = UIColor.systemOrangeColor;
    probe.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:probe];
    [NSLayoutConstraint activateConstraints:@[
        [probe.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [probe.widthAnchor constraintEqualToConstant:60],
        [probe.heightAnchor constraintEqualToConstant:6],
        [probe.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor]
    ]];
    for (NSNotificationName name in @[UIKeyboardWillChangeFrameNotification,
                                      UIKeyboardDidChangeFrameNotification,
                                      UIKeyboardWillShowNotification, UIKeyboardWillHideNotification]) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(changed:) name:name object:nil];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    BOOL wide = self.view.bounds.size.width > self.view.bounds.size.height;
    CGFloat x = CGRectGetMinX(safe) + 18, y = CGRectGetMinY(safe) + 8;
    CGFloat width = safe.size.width - 36;
    _actions.frame = CGRectMake(x, y, width - 116, 32);
    _change.frame = CGRectMake(x + width - 116, y, 116, 36);
    CGFloat column = floor((width + 12) / (wide ? 3 : 2));
    _amount.frame = CGRectMake(x, y + 40, column - 12, 48);
    _phone.frame = CGRectMake(x + column, y + 40, column - 12, 48);
    _notes.frame = wide ? CGRectMake(x + column * 2, y + 40, column - 12, 48)
                        : CGRectMake(x, y + 104, width, 84);
}

- (void)updateActions {
    _actions.text = [NSString stringWithFormat:@"Next %ld   Close %ld", (long)_advanced, (long)_closed];
}

- (void)changeBar {
    if (!_amount.isFirstResponder) return;
    if (_amountBar.bounds.size.height == 44) {
        CGRect frame = _amountBar.frame;
        frame.size.height = 68;
        _amountBar.frame = frame;
    } else {
        _amount.inputAccessoryView = _amount.inputAccessoryView ? nil : _amountBar;
    }
    [_amount reloadInputViews];
}

- (void)close {
    _closed++;
    [self updateActions];
    [self.view endEditing:YES];
}

- (void)advance {
    _advanced++;
    [self updateActions];
    if (_amount.isFirstResponder) [_phone becomeFirstResponder];
    else if (_notes.isFirstResponder) [_amount becomeFirstResponder];
}

- (void)changed:(NSNotification *)note {
    CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    if ([note.name isEqual:UIKeyboardWillChangeFrameNotification]) _will = end;
    if ([note.name isEqual:UIKeyboardDidChangeFrameNotification]) _did = end;
    if ([note.name isEqual:UIKeyboardWillShowNotification]) _shown++;
    if ([note.name isEqual:UIKeyboardWillHideNotification]) _hidden++;
}

- (NSArray *)barFrame:(UIView *)bar {
    if (!bar.window || bar.window != self.view.window) return @[];
    return rect([bar convertRect:bar.bounds toView:bar.window]);
}

- (NSDictionary *)measurements {
    NSString *focus = _amount.isFirstResponder ? @"amount" : _phone.isFirstResponder ? @"phone"
        : _notes.isFirstResponder ? @"notes" : @"none";
    return @{
        @"focus": focus, @"values": @[_amount.text ?: @"", _phone.text ?: @"", _notes.text ?: @""],
        @"actions": @[@(_advanced), @(_closed)], @"visibility": @[@(_shown), @(_hidden)],
        @"amount": [self barFrame:_amountBar], @"notes": [self barFrame:_notesBar],
        @"guide": rect(self.view.keyboardLayoutGuide.layoutFrame),
        @"will": rect(_will), @"did": rect(_did)
    };
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [DraftScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface DraftApp : UIResponder <UIApplicationDelegate>
@end
@implementation DraftApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(DraftApp.class));
    }
}
