// Observe only the injected authorization API. No coordinates or system URLs.
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>

static BOOL simulated(void) {
    if (!NSClassFromString(@"AppSimAsk")) return NO;
    SEL selectors[] = {@selector(setDelegate:), @selector(authorizationStatus),
                       @selector(requestWhenInUseAuthorization)};
    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(SEL); ++i) {
        Method method = class_getInstanceMethod(CLLocationManager.class, selectors[i]);
        if (!method || !imp_getBlock(method_getImplementation(method))) return NO;
    }
    return YES;
}

@interface PermissionScreen : UIViewController <CLLocationManagerDelegate>
@property(nonatomic, strong) CLLocationManager *manager;
@property(nonatomic, strong) CLLocationManager *observer;
@property(nonatomic, strong) UILabel *callbacks;
@property(nonatomic) NSUInteger requesterCount;
@property(nonatomic) NSUInteger observerCount;
@property(nonatomic, strong) UILabel *visible;
@property(nonatomic, strong) UILabel *callback;
@property(nonatomic, strong) UILabel *returns;
@property(nonatomic) BOOL background;
@property(nonatomic) NSUInteger count;
@end

@implementation PermissionScreen
- (UILabel *)label:(NSString *)identifier top:(CGFloat)y {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(24, y, 330, 44)];
    label.accessibilityIdentifier = identifier;
    [self.view addSubview:label];
    return label;
}

- (NSString *)authorization {
    if (!self.manager || !simulated()) return @"Unavailable";
    switch (self.manager.authorizationStatus) {
        case kCLAuthorizationStatusNotDetermined: return @"Undetermined";
        case kCLAuthorizationStatusDenied: return @"Denied";
        case kCLAuthorizationStatusAuthorizedWhenInUse: return @"While in use";
        default: return @"Unexpected";
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.visible = [self label:@"visible" top:100];
    self.callback = [self label:@"callback" top:150];
    self.returns = [self label:@"returns" top:200];
    self.callbacks = [self label:@"callbacks" top:330];
    self.callbacks.text = @"0 0";
    self.visible.text = @"Unavailable";
    self.callback.text = @"Waiting";
    self.returns.text = @"0";
    if (!simulated()) return;
    self.manager = [CLLocationManager new];
    self.manager.delegate = self;
    // The second manager observes the same authorization without requesting it.
    self.observer = [CLLocationManager new];
    self.observer.delegate = self;
    self.visible.text = [self authorization];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = CGRectMake(24, 260, 330, 52);
    button.accessibilityIdentifier = @"request";
    [button setTitle:@"Request permission" forState:UIControlStateNormal];
    [button addTarget:self action:@selector(request) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
}

- (void)request {
    if (simulated()) [self.manager requestWhenInUseAuthorization];
    else self.visible.text = @"Unavailable";
}

- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    if (manager == self.manager) ++self.requesterCount;
    if (manager == self.observer) ++self.observerCount;
    self.callbacks.text = [NSString stringWithFormat:@"%lu %lu",
        (unsigned long)self.requesterCount, (unsigned long)self.observerCount];
    if (manager != self.manager) return;
    self.callback.text = [self authorization];
    if (!self.background) self.visible.text = self.callback.text;
}

- (void)resume {
    // A permission sheet also makes the scene inactive. Count only full
    // background trips and read the current status independently on return.
    if (!self.background) return;
    self.background = NO;
    self.visible.text = [self authorization];
    self.returns.text = @(++self.count).stringValue;
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) PermissionScreen *screen;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.screen = [PermissionScreen new];
    self.window.rootViewController = self.screen;
    [self.window makeKeyAndVisible];
}
- (void)sceneDidEnterBackground:(UIScene *)scene { self.screen.background = YES; }
- (void)sceneDidBecomeActive:(UIScene *)scene { [self.screen resume]; }
@end

@interface PermissionApp : UIResponder <UIApplicationDelegate>
@end
@implementation PermissionApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(PermissionApp.class));
    }
}
