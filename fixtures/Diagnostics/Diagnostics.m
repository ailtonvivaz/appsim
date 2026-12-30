// A regular simulator app. The optional event channel uses Foundation only.
#import <UIKit/UIKit.h>
#include <signal.h>
#include <unistd.h>

static void post(NSDictionary *fields) {
    [NSNotificationCenter.defaultCenter postNotificationName:@"AppsimDiagnosticEvent"
                                                      object:nil userInfo:fields];
}

static void emit(NSString *level, NSString *event) {
    post(@{ @"level": level, @"event": event });
}

@interface DiagnosticsScreen : UIViewController
@property(nonatomic, strong) UILabel *state;
@property(nonatomic, strong) NSMutableData *allocation;
@end

@implementation DiagnosticsScreen
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.state = [[UILabel alloc] initWithFrame:CGRectMake(24, 88, 300, 40)];
    self.state.accessibilityIdentifier = @"state";
    self.state.text = @"Ready";
    [self.view addSubview:self.state];
    [self button:@"emit" title:@"Emit events" top:150 action:@selector(emitEvents)];
    [self button:@"burst" title:@"Fill event buffer" top:210 action:@selector(burst)];
    [self button:@"work" title:@"Exercise CPU and memory" top:270 action:@selector(exercise)];
    [self button:@"stall" title:@"Block main queue for two seconds" top:330 action:@selector(stall)];
    [self button:@"crash" title:@"Terminate fixture by signal" top:390 action:@selector(crash)];
    emit(@"info", @"ready");
}

- (void)button:(NSString *)name title:(NSString *)title top:(CGFloat)y action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = CGRectMake(16, y, 340, 48);
    button.accessibilityIdentifier = name;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
}

- (void)emitEvents {
    emit(@"debug", @"network_started");
    emit(@"info", @"action");
    emit(@"warning", @"network_retry");
    emit(@"error", @"network_failed");
    emit(@"fault", @"failure");
    emit(@"debug", @"operation_cancelled");

    // Every invalid notification is dropped as a whole, including any
    // attempt to impersonate an agent-only event or add arbitrary text.
    NSString *canary = @"diagnostics-private-canary";
    emit(@"fault", canary);
    emit(@"fault", @"main_stalled");
    emit(@"fault", @"failure\0diagnostics-private-canary");
    emit(canary, @"failure");
    post(@{ @"event": @"action", @"level": @"info", @"message": canary });
    post(@{ @"event": @"action", @"level": @1 });
    post(@{ @"event": @[canary], @"level": @"info" });
    [NSNotificationCenter.defaultCenter postNotificationName:@"AppsimDiagnosticEvent"
                                                      object:canary
                                                    userInfo:@{ @"event": @"action", @"level": @"info" }];
    static const char output[] = "APPSIM fault diagnostics-private-canary\n";
    write(STDERR_FILENO, output, sizeof output - 1);
    self.state.text = @"Emitted";
}

- (void)burst {
    for (int i = 0; i < 320; ++i) emit(@"error", @"validation_failed");
    self.state.text = @"Sent";
}

- (void)exercise {
    self.allocation = [NSMutableData dataWithLength:16 * 1024 * 1024];
    volatile uint32_t *words = self.allocation.mutableBytes;
    size_t count = self.allocation.length / sizeof(*words);
    for (size_t i = 0; i < count; ++i) words[i] = (uint32_t)i;
    self.state.text = @"Allocated";
    [UIView animateWithDuration:0.4 animations:^{ self.state.alpha = 0.7; }
                     completion:^(BOOL finished) { self.state.alpha = 1; }];
    emit(@"info", @"storage_write");
}

- (void)stall {
    self.state.text = @"Queued";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        emit(@"info", @"action");
        [NSThread sleepForTimeInterval:2];
        self.state.text = @"Recovered";
        emit(@"info", @"render_completed");
    });
}

- (void)crash {
    self.state.text = @"Exiting";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        emit(@"fault", @"failure");
        raise(SIGKILL);
    });
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [DiagnosticsScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface DiagnosticsApp : UIResponder <UIApplicationDelegate>
@end
@implementation DiagnosticsApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(DiagnosticsApp.class));
    }
}
