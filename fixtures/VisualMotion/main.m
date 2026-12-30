#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

// All frames, text, accessibility properties and hierarchy remain unchanged.
// Only the painted surface advances. A tree-only quiet period is insufficient.
@interface MotionScreen : UIViewController
@end

@implementation MotionScreen {
    UIView *_swatch, *_progress;
    UILabel *_title;
    UIStackView *_buttons;
    CADisplayLink *_link;
    CFTimeInterval _start;
    BOOL _once;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _title = [UILabel new];
    _title.text = @"Color study";
    _title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightSemibold];
    _swatch = [UIView new];
    _swatch.isAccessibilityElement = YES;
    _swatch.accessibilityTraits = UIAccessibilityTraitImage;
    _swatch.accessibilityLabel = @"Swatch";
    _swatch.accessibilityIdentifier = @"motion.panel";
    _swatch.layer.cornerCurve = kCACornerCurveContinuous;
    _swatch.layer.cornerRadius = 24;
    _swatch.clipsToBounds = YES;
    _progress = [UIView new];
    _progress.backgroundColor = [UIColor colorWithWhite:1 alpha:.75];
    _progress.layer.anchorPoint = CGPointZero;
    _progress.accessibilityElementsHidden = YES;
    [_swatch addSubview:_progress];
    _buttons = [UIStackView new];
    _buttons.distribution = UIStackViewDistributionFillEqually;
    _buttons.spacing = 8;
    for (NSString *name in @[@"play", @"once", @"freeze"]) {
        // A system button can leave a slightly different label raster after
        // activation. Keep the entire control area independent of the swatch.
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.backgroundColor = UIColor.systemIndigoColor;
        button.layer.cornerRadius = 14;
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [button setTitle:name.capitalizedString forState:UIControlStateNormal];
        button.accessibilityIdentifier = name;
        [button addTarget:self action:@selector(change:) forControlEvents:UIControlEventTouchUpInside];
        [_buttons addArrangedSubview:button];
    }
    for (UIView *view in @[_title, _swatch, _buttons]) [self.view addSubview:view];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = self.view.safeAreaLayoutGuide.layoutFrame;
    CGFloat w = MIN(420, CGRectGetWidth(area) - 40), x = CGRectGetMidX(area) - w / 2;
    CGFloat y = CGRectGetMidY(self.view.bounds);
    CGFloat half = MAX(54, MIN(145, CGRectGetHeight(area) / 2 - 94));
    _swatch.frame = CGRectMake(x, y - half, w, 2 * half);
    _progress.bounds = CGRectMake(0, 0, w - 48, 6);
    _progress.center = CGPointMake(24, 2 * half - 28);
    _title.frame = CGRectMake(x, y - half - 50, w, 38);
    _buttons.frame = CGRectMake(x, y + half + 18, w, 48);
}

- (void)drawProgress:(CGFloat)t {
    _progress.transform = CGAffineTransformMakeScale(MAX(.001, t), 1);
    _swatch.backgroundColor = [UIColor colorWithRed:(56 - 44*t) / 255.0
                                             green:(60 + 88*t) / 255.0
                                              blue:(214 - 102*t) / 255.0 alpha:1];
}

- (void)stop {
    [_link invalidate];
    _link = nil;
    [self drawProgress:1];
}

- (void)tick:(CADisplayLink *)link {
    double progress = MAX(0, (link.timestamp - _start) / .8);
    if (_once && progress >= 1) [self stop];
    else [self drawProgress:fmod(progress, 1.0)];
}

- (void)startOnce:(BOOL)once {
    _once = once;
    _start = CACurrentMediaTime();
    [self drawProgress:0];
    if (_link) return;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)change:(UIButton *)sender {
    if ([sender.accessibilityIdentifier isEqual:@"freeze"]) [self stop];
    else [self startOnce:[sender.accessibilityIdentifier isEqual:@"once"]];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self startOnce:NO];
}

- (void)viewDidDisappear:(BOOL)animated {
    [self stop];
    [super viewDidDisappear:animated];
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
