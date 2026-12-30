#import <CoreMotion/CoreMotion.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>

#if !TARGET_OS_SIMULATOR
#error This fixture is only for simulator builds.
#endif

// Refuse to instantiate a manager until every sensor entry point this
// fixture uses belongs to the injected agent, even when opened directly.
static BOOL simulated(void) {
    const char *base = getenv("APPSIM_DIR"), *agent = getenv("APPSIM_AGENT");
    if (!base || !agent || !getenv("APPSIM_SOCK") ||
        ![@(agent) isEqualToString:[@(base) stringByAppendingPathComponent:@"bin/agent.dylib"]]) return NO;
    if (class_getMethodImplementation(CMMotionManager.class, @selector(init)) !=
        class_getMethodImplementation(NSObject.class, @selector(init))) return NO;
    SEL selectors[] = {
        @selector(isAccelerometerAvailable), @selector(isGyroAvailable), @selector(isDeviceMotionAvailable),
        @selector(isMagnetometerAvailable), @selector(isAccelerometerActive), @selector(isGyroActive),
        @selector(startAccelerometerUpdates), @selector(startGyroUpdates),
        @selector(accelerometerUpdateInterval), @selector(setAccelerometerUpdateInterval:),
        @selector(gyroUpdateInterval), @selector(setGyroUpdateInterval:),
        @selector(startAccelerometerUpdatesToQueue:withHandler:), @selector(startGyroUpdatesToQueue:withHandler:),
        @selector(accelerometerData), @selector(gyroData), @selector(stopAccelerometerUpdates),
        @selector(stopGyroUpdates),
    };
    for (size_t i = 0; i < sizeof(selectors) / sizeof(*selectors); ++i) {
        Method method = class_getInstanceMethod(CMMotionManager.class, selectors[i]);
        Dl_info origin = {0};
        if (!method || !dladdr((const void *)method_getImplementation(method), &origin)
            || !origin.dli_fname || strcmp(agent, origin.dli_fname)) return NO;
    }
    return YES;
}

static id acceleration(CMAccelerometerData *sample) {
    if (!sample) return NSNull.null;
    CMAcceleration a = sample.acceleration;
    return @[@(a.x), @(a.y), @(a.z)];
}

static id rotation(CMGyroData *sample) {
    if (!sample) return NSNull.null;
    CMRotationRate r = sample.rotationRate;
    return @[@(r.x), @(r.y), @(r.z)];
}

// Exercise normal app code that logs or serializes a sample after receipt.
static BOOL validSample(CMLogItem *sample, Class type, NSOperationQueue *queue) {
    if (!queue || NSOperationQueue.currentQueue != queue || ![sample isKindOfClass:type] ||
        sample.timestamp <= 0 || !sample.description.length) return NO;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:sample requiringSecureCoding:YES error:NULL];
    if (!data) return NO;
    CMLogItem *copy = [NSKeyedUnarchiver unarchivedObjectOfClass:type fromData:data error:NULL];
    if (!copy || copy.timestamp != sample.timestamp) return NO;
    if (type == CMAccelerometerData.class) return [acceleration((id)sample) isEqual:acceleration((id)copy)];
    return [rotation((id)sample) isEqual:rotation((id)copy)];
}

@interface MotionScreen : UIViewController
@end

@implementation MotionScreen {
    CMMotionManager *_listener, *_poller;
    NSOperationQueue *_queue;
    UILabel *_status, *_metrics;
    CMAccelerometerData *_acceleration;
    CMGyroData *_rotation;
    NSUInteger _accelerations, _rotations, _began, _ended, _errors, _drained;
    UIEvent *_shake;
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self becomeFirstResponder];
    [self refresh];
}

- (UILabel *)label:(NSString *)name y:(CGFloat)y {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(22, y, 320, 40)];
    label.accessibilityIdentifier = name;
    label.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:label];
    return label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _status = [self label:@"status" y:90];
    _metrics = [self label:@"metrics" y:140];
    _status.text = @"Unavailable";
    if (!simulated()) return;
    _listener = [CMMotionManager new];
    _poller = [CMMotionManager new];
    _listener.accelerometerUpdateInterval = 0.05;
    _listener.gyroUpdateInterval = 0.02;
    if (!_listener.accelerometerAvailable || !_listener.gyroAvailable ||
        _listener.accelerometerUpdateInterval != 0.05 || _listener.gyroUpdateInterval != 0.02 ||
        _listener.deviceMotionAvailable || _listener.magnetometerAvailable) return;
    _queue = [NSOperationQueue new];
    _queue.maxConcurrentOperationCount = 1;
    NSArray *names = @[@"listen", @"poll", @"read", @"suspend", @"resume", @"stop", @"release"];
    for (NSUInteger i = 0; i < names.count; ++i) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(22, 196 + i * 56, 320, 48);
        button.accessibilityIdentifier = names[i];
        [button setTitle:names[i] forState:UIControlStateNormal];
        [button addTarget:self action:@selector(perform:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
    }
    _status.text = @"Ready";
    [self refresh];
}

- (void)refresh {
    if (!_queue) return;
    CMAccelerometerData *a = _poller.accelerometerData;
    CMGyroData *r = _poller.gyroData;
    NSDictionary *values = @{
        @"listening":@(_listener.accelerometerActive && _listener.gyroActive),
        @"polling":@(_poller.accelerometerActive && _poller.gyroActive),
        @"acceleration":acceleration(_acceleration), @"rotation":rotation(_rotation),
        @"poll_a":acceleration(a), @"poll_r":rotation(r),
        @"same_time":@(a && r && a.timestamp > 0 && a.timestamp == r.timestamp &&
                        a.timestamp == _acceleration.timestamp && r.timestamp == _rotation.timestamp),
        @"accelerations":@(_accelerations), @"rotations":@(_rotations),
        @"errors":@(_errors), @"began":@(_began), @"ended":@(_ended),
        @"suspended":@(_queue.suspended), @"drained":@(_drained), @"focused":@(self.isFirstResponder),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:values options:0 error:NULL];
    _metrics.text = [NSString stringWithFormat:@"Acceleration %lu   Rotation %lu   Shakes %lu",
        (unsigned long)_accelerations, (unsigned long)_rotations, (unsigned long)_ended];
    _metrics.accessibilityValue = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

- (void)listen {
    __weak typeof(self) weakSelf = self;
    __weak NSOperationQueue *expectedQueue = _queue;
    if (!_listener) _listener = [CMMotionManager new];
    [_listener startAccelerometerUpdatesToQueue:_queue withHandler:^(CMAccelerometerData *data, NSError *error) {
        BOOL ok = !error && validSample(data, CMAccelerometerData.class, expectedQueue);
        dispatch_async(dispatch_get_main_queue(), ^{
            MotionScreen *screen = weakSelf;
            if (!screen) return;
            if (!ok || data.timestamp <= screen->_acceleration.timestamp) ++screen->_errors;
            screen->_acceleration = [data copy];
            ++screen->_accelerations;
            [screen refresh];
        });
    }];
    [_listener startGyroUpdatesToQueue:_queue withHandler:^(CMGyroData *data, NSError *error) {
        BOOL ok = !error && validSample(data, CMGyroData.class, expectedQueue);
        dispatch_async(dispatch_get_main_queue(), ^{
            MotionScreen *screen = weakSelf;
            if (!screen) return;
            if (!ok || data.timestamp <= screen->_rotation.timestamp) ++screen->_errors;
            screen->_rotation = [data copy];
            ++screen->_rotations;
            [screen refresh];
        });
    }];
}

- (void)perform:(UIButton *)button {
    if (!simulated()) return;
    NSString *action = button.accessibilityIdentifier;
    if ([action isEqual:@"listen"]) [self listen];
    if ([action isEqual:@"poll"]) {
        [_poller startAccelerometerUpdates];
        [_poller startGyroUpdates];
    }
    if ([action isEqual:@"suspend"]) _queue.suspended = YES;
    if ([action isEqual:@"resume"]) {
        __weak typeof(self) weakSelf = self;
        [_queue addBarrierBlock:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                MotionScreen *screen = weakSelf;
                if (!screen) return;
                ++screen->_drained;
                [screen refresh];
            });
        }];
        _queue.suspended = NO;
    }
    if ([action isEqual:@"stop"]) {
        for (CMMotionManager *manager in @[_listener ?: _poller, _poller]) {
            [manager stopAccelerometerUpdates];
            [manager stopGyroUpdates];
        }
    }
    if ([action isEqual:@"release"]) _listener = nil;
    [self becomeFirstResponder];
    [self refresh];
}

- (void)motionBegan:(UIEventSubtype)motion withEvent:(UIEvent *)event {
    if (motion != UIEventSubtypeMotionShake || event.type != UIEventTypeMotion ||
        event.subtype != motion || event.timestamp <= 0 || _shake) ++_errors;
    _shake = event;
    ++_began;
    [self refresh];
}

- (void)motionEnded:(UIEventSubtype)motion withEvent:(UIEvent *)event {
    if (!_shake || event != _shake || motion != UIEventSubtypeMotionShake) ++_errors;
    _shake = nil;
    ++_ended;
    [self refresh];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [MotionScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface MotionApp : UIResponder <UIApplicationDelegate>
@end
@implementation MotionApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(MotionApp.class));
    }
}
