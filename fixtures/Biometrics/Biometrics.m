#import <UIKit/UIKit.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <objc/runtime.h>

// The fixture is inert in an ordinary simulator or with the launch flag off.
// Check every method we exercise before constructing an LAContext.
static BOOL simulated(void) {
    if (!NSClassFromString(@"AppSimBiometricContext")) return NO;
    SEL methods[] = {@selector(canEvaluatePolicy:error:), @selector(evaluatePolicy:localizedReason:reply:),
                     @selector(biometryType), @selector(invalidate), @selector(setInteractionNotAllowed:)};
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(SEL); ++i) {
        Method method = class_getInstanceMethod(LAContext.class, methods[i]);
        if (!method || !imp_getBlock(method_getImplementation(method))) return NO;
    }
    return YES;
}

static NSString *outcome(BOOL success, NSError *error) {
    if (success && !error) return @"Matched";
    if (success || ![error.domain isEqual:LAErrorDomain]) return @"Invalid reply";
    switch (error.code) {
        case LAErrorAuthenticationFailed: return @"Non-match";
        case LAErrorUserCancel: return @"User cancel";
        case LAErrorAppCancel: return @"App cancel";
        case LAErrorSystemCancel: return @"System cancel";
        case LAErrorBiometryLockout: return @"Lockout";
        case LAErrorBiometryNotAvailable: return @"Unavailable";
        case LAErrorBiometryNotEnrolled: return @"Not enrolled";
        case LAErrorInvalidContext: return @"Invalid context";
        case LAErrorNotInteractive: return @"Not interactive";
        default: return @"Unexpected error";
    }
}

static NSString *typeName(LABiometryType type) {
    switch (type) {
        case LABiometryTypeNone: return @"None";
        case LABiometryTypeTouchID: return @"Touch ID";
        case LABiometryTypeFaceID: return @"Face ID";
        default: return @"Unknown";
    }
}

@interface BiometricScreen : UIViewController
@property(nonatomic, strong) LAContext *context;
@property(nonatomic, strong) LAContext *second;
@property(nonatomic, strong) UILabel *result;
@property(nonatomic, strong) UILabel *sensor;
@property(nonatomic, strong) UILabel *callbacks;
@property(nonatomic) NSUInteger count;
@end

@implementation BiometricScreen
- (UILabel *)label:(NSString *)identifier top:(CGFloat)y text:(NSString *)text {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(24, y, 320, 44)];
    label.accessibilityIdentifier = identifier;
    label.text = text;
    [self.view addSubview:label];
    return label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.result = [self label:@"bio-result" top:110 text:@"Disabled"];
    self.sensor = [self label:@"bio-sensor" top:158 text:@"None"];
    self.callbacks = [self label:@"bio-callbacks" top:206 text:@"0"];
    if (!simulated()) return;
    self.result.text = @"Ready";
    NSArray *actions = @[@"probe", @"begin", @"owner", @"noninteractive", @"invalidate",
                         @"retry", @"overlap", @"release"];
    for (NSUInteger i = 0; i < actions.count; ++i) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(16 + (i % 2) * 168, 274 + (i / 2) * 60, 160, 48);
        button.accessibilityIdentifier = actions[i];
        [button setTitle:actions[i] forState:UIControlStateNormal];
        [button addTarget:self action:@selector(perform:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
    }
}

- (void)perform:(UIButton *)sender {
    if (!simulated()) return;
    NSString *action = sender.accessibilityIdentifier;
    LAPolicy policy = LAPolicyDeviceOwnerAuthenticationWithBiometrics;
    if ([action isEqual:@"probe"]) {
        LAContext *probe = [LAContext new];
        NSError *error = nil;
        BOOL ok = [probe canEvaluatePolicy:policy error:&error];
        self.sensor.text = typeName(probe.biometryType);
        self.result.text = ok && !error ? @"Available" : outcome(ok, error);
        return;
    }
    if ([action isEqual:@"invalidate"]) {
        [self.context invalidate];
        return;
    }
    if ([action isEqual:@"release"]) {
        self.context = nil;
        return;
    }
    if ([action isEqual:@"owner"]) policy = LAPolicyDeviceOwnerAuthentication;
    if ([action isEqual:@"overlap"]) self.second = [LAContext new];
    else if (![action isEqual:@"retry"]) self.context = [LAContext new];
    LAContext *context = [action isEqual:@"overlap"] ? self.second : self.context;
    if (!context) return;
    self.result.text = @"Pending";
    if ([action isEqual:@"noninteractive"]) context.interactionNotAllowed = YES;
    __weak BiometricScreen *weakSelf = self;
    [context evaluatePolicy:policy localizedReason:@"Fixture-only reason" reply:^(BOOL success, NSError *error) {
        NSString *result = [NSThread isMainThread] ? @"Synchronous reply" : outcome(success, error);
        dispatch_async(dispatch_get_main_queue(), ^{
            BiometricScreen *screen = weakSelf;
            screen.count += 1;
            screen.callbacks.text = [NSString stringWithFormat:@"%lu", (unsigned long)screen.count];
            screen.result.text = result;
        });
    }];
    self.sensor.text = typeName(context.biometryType);
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [BiometricScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface BiometricApp : UIResponder <UIApplicationDelegate>
@end
@implementation BiometricApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(BiometricApp.class));
    }
}
