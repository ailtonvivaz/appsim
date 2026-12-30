#import <UIKit/UIKit.h>

@interface PanelScreen : UIViewController
@end

@implementation PanelScreen {
    UIView *_panel;
    UIButton *_decoy;
    UILabel *_focus, *_count, *_plainValue, *_secureLength;
}

- (UILabel *)label:(NSString *)name text:(NSString *)text frame:(CGRect)frame {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.accessibilityIdentifier = name;
    label.text = text;
    label.textAlignment = NSTextAlignmentCenter;
    return label;
}

- (UIButton *)button:(NSString *)name title:(NSString *)title frame:(CGRect)frame action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = frame;
    button.accessibilityIdentifier = name;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    [self.view addSubview:[self button:@"present" title:@"Compose"
        frame:CGRectMake(40, 142, 310, 48) action:@selector(showPanel)]];
    _count = [self label:@"under-count" text:@"0" frame:CGRectMake(40, 400, 310, 44)];
    [self.view addSubview:_count];
    [self.view addSubview:[self button:@"under" title:@"Background action"
        frame:CGRectMake(40, 458, 310, 48) action:@selector(increment)]];
}

- (void)increment { _count.text = @(_count.text.integerValue + 1).stringValue; }

- (UITextField *)field:(NSString *)name title:(NSString *)title y:(CGFloat)y {
    UITextField *field = [[UITextField alloc] initWithFrame:CGRectMake(40, y, 310, 48)];
    field.accessibilityIdentifier = name;
    field.accessibilityLabel = title;
    field.placeholder = title;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    [field addTarget:self action:@selector(began:) forControlEvents:UIControlEventEditingDidBegin];
    [field addTarget:self action:@selector(ended:) forControlEvents:UIControlEventEditingDidEnd];
    [field addTarget:self action:@selector(changed:) forControlEvents:UIControlEventEditingChanged];
    [_panel addSubview:field];
    return field;
}

- (void)showPanel {
    UIWindow *window = self.view.window;
    if (_panel || !window) return;
    // An unrelated window sibling can claim the same identifier as a real
    // keyboard key. The accessibility modal must still exclude this control.
    _decoy = [self button:@"appsim.keyboard.dismiss" title:@"Decoy action"
        frame:CGRectMake(50, 82, 160, 44) action:@selector(increment)];
    [window addSubview:_decoy];
    _panel = [[UIView alloc] initWithFrame:window.bounds];
    _panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _panel.accessibilityViewIsModal = YES;
    _panel.accessibilityIdentifier = @"panel";
    _panel.backgroundColor = UIColor.systemGroupedBackgroundColor;
    [_panel addSubview:[self label:@"heading" text:@"New mix" frame:CGRectMake(40, 82, 310, 44)]];
    [self field:@"plain" title:@"Name" y:142];
    [self field:@"secure" title:@"Private code" y:205].secureTextEntry = YES;
    UITextField *custom = [self field:@"custom" title:@"Palette" y:268];
    custom.inputView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 154)];
    custom.inputView.backgroundColor = UIColor.systemTealColor;
    _plainValue = [self label:@"plain-value" text:@"empty" frame:CGRectMake(40, 325, 160, 44)];
    _secureLength = [self label:@"secure-length" text:@"0" frame:CGRectMake(210, 325, 140, 44)];
    _focus = [self label:@"focus" text:@"idle" frame:CGRectMake(40, 380, 160, 48)];
    [_panel addSubview:_plainValue];
    [_panel addSubview:_secureLength];
    [_panel addSubview:_focus];
    [_panel addSubview:[self button:@"close" title:@"Close"
        frame:CGRectMake(210, 380, 140, 48) action:@selector(close)]];
    [window addSubview:_panel];
}

- (void)began:(UITextField *)field { _focus.text = field.accessibilityIdentifier; }
- (void)ended:(UITextField *)field {
    if ([_focus.text isEqual:field.accessibilityIdentifier]) _focus.text = @"idle";
}
- (void)changed:(UITextField *)field {
    if (field.secureTextEntry) _secureLength.text = @(field.text.length).stringValue;
    else if (!field.inputView) _plainValue.text = field.text.length ? field.text : @"empty";
}
- (void)close {
    [_panel endEditing:YES];
    [_decoy removeFromSuperview];
    [_panel removeFromSuperview];
    _panel = nil;
    _decoy = nil;
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [PanelScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface PanelApp : UIResponder <UIApplicationDelegate>
@end
@implementation PanelApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(PanelApp.class));
    }
}
