// Exercise only the injected in-process methods. Never request authorization
// or start a real location subscription if the simulation is unavailable.
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>

static BOOL simulated(void) {
    if (!NSClassFromString(@"AppSimAsk")) return NO;
    SEL methods[] = {@selector(setDelegate:), @selector(requestLocation),
                     @selector(startUpdatingLocation), @selector(stopUpdatingLocation),
                     @selector(location), @selector(authorizationStatus)};
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(SEL); ++i) {
        Method method = class_getInstanceMethod(CLLocationManager.class, methods[i]);
        if (!method || !imp_getBlock(method_getImplementation(method))) return NO;
    }
    Method service = class_getClassMethod(CLLocationManager.class, @selector(locationServicesEnabled));
    return service && imp_getBlock(method_getImplementation(service)) != nil;
}

@interface LocationScreen : UIViewController <CLLocationManagerDelegate>
@property(nonatomic, strong) CLLocationManager *manager;
@property(nonatomic, strong) UILabel *action;
@property(nonatomic, strong) UILabel *events;
@property(nonatomic, strong) UILabel *deliveries;
@property(nonatomic, strong) UILabel *service;
@property(nonatomic) NSUInteger updates;
@property(nonatomic) NSUInteger failures;
@property(nonatomic) NSUInteger actions;
@end

@implementation LocationScreen
- (UILabel *)label:(NSString *)identifier top:(CGFloat)y {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(20, y, 345, 48)];
    label.accessibilityIdentifier = identifier;
    label.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:label];
    return label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.action = [self label:@"action" top:100];
    self.events = [self label:@"events" top:160];
    self.deliveries = [self label:@"deliveries" top:490];
    self.service = [self label:@"service" top:550];
    self.service.text = @"Unread";
    self.deliveries.text = @"0 0";
    self.events.text = @"None";
    self.action.text = @"Unavailable";
    if (!simulated()) return;
    self.manager = [CLLocationManager new];
    self.manager.delegate = self;
    NSArray *actions = @[@"request", @"watch", @"stop", @"read"];
    for (NSUInteger i = 0; i < actions.count; ++i) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(20, 240 + i * 60, 320, 50);
        button.accessibilityIdentifier = actions[i];
        [button setTitle:actions[i] forState:UIControlStateNormal];
        [button addTarget:self action:@selector(perform:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
    }
    self.action.text = @"Ready";
}

- (void)perform:(UIButton *)button {
    if (!simulated()) {
        self.action.text = @"Unavailable";
        return;
    }
    NSString *name = button.accessibilityIdentifier;
    if ([name isEqual:@"request"]) [self.manager requestLocation];
    if ([name isEqual:@"watch"]) [self.manager startUpdatingLocation];
    if ([name isEqual:@"stop"]) [self.manager stopUpdatingLocation];
    if ([name isEqual:@"read"]) {
        self.service.text = [NSString stringWithFormat:@"%@ %d %@",
            CLLocationManager.locationServicesEnabled ? @"on" : @"off",
            (int)self.manager.authorizationStatus, self.manager.location ? @"fix" : @"empty"];
    }
    // Acknowledge after the simulator's queued operation, even when a
    // one-shot is still waiting and no delegate event is expected.
    dispatch_async(dispatch_get_main_queue(), ^{
        self.action.text = [NSString stringWithFormat:@"%@ %lu", name, (unsigned long)++self.actions];
    });
}

- (void)append:(NSString *)event {
    self.deliveries.text = [NSString stringWithFormat:@"%lu %lu",
        (unsigned long)self.updates, (unsigned long)self.failures];
    self.events.text = [self.events.text isEqual:@"None"] ? event :
        [self.events.text stringByAppendingFormat:@" | %@", event];
}

- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    ++self.updates;
    if (locations.count != 1) return [self append:@"Unexpected batch"];
    CLLocationCoordinate2D point = locations.firstObject.coordinate;
    [self append:[NSString stringWithFormat:@"%.2f %.2f", point.latitude, point.longitude]];
}

- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    ++self.failures;
    BOOL denied = [error.domain isEqual:kCLErrorDomain] && error.code == kCLErrorDenied;
    [self append:denied ? @"Denied" : @"Unexpected error"];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [LocationScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface LocationApp : UIResponder <UIApplicationDelegate>
@end
@implementation LocationApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(LocationApp.class));
    }
}
