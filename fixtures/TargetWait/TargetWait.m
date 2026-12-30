#import <UIKit/UIKit.h>

static const NSTimeInterval interval = 0.065;
enum { DisabledTick = 6, MovingTick = 12, ReadyTick = 27 };

@interface TargetWaitScreen : UIViewController
- (void)advance;
@end

@implementation TargetWaitScreen {
    UILabel *_pulse, *_phase, *_effects, *_early;
    UIControl *_lane;
    UIButton *_target;
    NSTimer *_clock;
    NSInteger _tick, _pulses, _effectCount, _earlyCount;
    BOOL _started, _armed;
}

- (UILabel *)reading:(NSString *)identifier y:(CGFloat)y {
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(24, y, 150, 30)];
    title.text = identifier.capitalizedString;
    [self.view addSubview:title];
    UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(184, y, 152, 30)];
    value.accessibilityIdentifier = identifier;
    value.text = @"0";
    [self.view addSubview:value];
    return value;
}

- (UIButton *)button:(NSString *)identifier title:(NSString *)title frame:(CGRect)frame {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = frame;
    button.accessibilityIdentifier = identifier;
    [button setTitle:title forState:UIControlStateNormal];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _pulse = [self reading:@"pulse" y:80];
    _phase = [self reading:@"phase" y:112];
    _phase.text = @"idle";
    _effects = [self reading:@"effects" y:144];
    _early = [self reading:@"early" y:176];

    UIButton *start = [self button:@"start" title:@"Start" frame:CGRectMake(24, 222, 312, 48)];
    [start addTarget:self action:@selector(start) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:start];

    // The full swept area catches contacts at stale coordinates, including
    // those that miss the button entirely or arrive while it is disabled.
    _lane = [[UIControl alloc] initWithFrame:CGRectMake(24, 292, 312, 52)];
    _lane.backgroundColor = UIColor.secondarySystemBackgroundColor;
    _lane.isAccessibilityElement = NO;
    [_lane addTarget:self action:@selector(contact:) forControlEvents:UIControlEventTouchDown];
    [self.view addSubview:_lane];
    _target = [self button:@"target" title:@"Target" frame:CGRectMake(0, 0, 120, 52)];
    _target.backgroundColor = UIColor.tertiarySystemFillColor;
    [_target addTarget:self action:@selector(contact:) forControlEvents:UIControlEventTouchDown];
    [_target addTarget:self action:@selector(released) forControlEvents:UIControlEventTouchUpInside];

    [self.view addSubview:[self button:@"duplicate" title:@"Option A" frame:CGRectMake(24, 368, 148, 48)]];
    [self.view addSubview:[self button:@"duplicate" title:@"Option B" frame:CGRectMake(188, 368, 148, 48)]];

    __weak TargetWaitScreen *screen = self;
    _clock = [NSTimer timerWithTimeInterval:interval repeats:YES block:^(NSTimer *timer) {
        [screen advance];
    }];
    [NSRunLoop.mainRunLoop addTimer:_clock forMode:NSRunLoopCommonModes];
}

- (void)dealloc {
    [_clock invalidate];
}

- (void)start {
    _started = YES;
}

- (void)advance {
    _pulse.text = @(++_pulses).stringValue;
    if (!_started || _tick == ReadyTick) return;
    _tick++;
    if (_tick == DisabledTick) {
        _target.enabled = NO;
        _target.userInteractionEnabled = NO;
        [_lane addSubview:_target];
        _phase.text = @"disabled";
    } else if (_tick >= MovingTick) {
        _target.enabled = YES;
        _target.userInteractionEnabled = YES;
        CGFloat offset = 12 * (_tick - MovingTick + 1);
        _target.frame = CGRectMake(offset, 0, 120, 52);
        _phase.text = _tick == ReadyTick ? @"ready" : @"moving";
    }
}

- (void)contact:(UIControl *)sender {
    // A touch beginning during motion must stay early even if it ends after
    // the final tick, while the button is stationary under the finger.
    _armed = sender == _target && _tick == ReadyTick;
    if (!_armed) _early.text = @(++_earlyCount).stringValue;
}

- (void)released {
    if (!_armed) return;
    _armed = NO;
    _effects.text = @(++_effectCount).stringValue;
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [TargetWaitScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface TargetWaitApp : UIResponder <UIApplicationDelegate>
@end
@implementation TargetWaitApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(TargetWaitApp.class));
    }
}
