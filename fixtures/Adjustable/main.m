#import <UIKit/UIKit.h>

static UILabel *label(UIView *parent, NSString *identifier, NSString *text, CGFloat size) {
    UILabel *view = [UILabel new];
    view.accessibilityIdentifier = identifier;
    view.text = text;
    view.font = [UIFont systemFontOfSize:size weight:UIFontWeightMedium];
    view.adjustsFontSizeToFitWidth = YES;
    view.minimumScaleFactor = .75;
    [parent addSubview:view];
    return view;
}

@interface CountScreen : UIViewController
- (void)didAdjust:(NSString *)name step:(NSInteger)step;
- (void)didTap;
@end

// The virtual element's host has no custom accessibility actions of its own.
@interface CountTile : UIControl
@property(nonatomic, weak) CountScreen *screen;
@property(nonatomic) NSInteger number;
- (instancetype)initWithTitle:(NSString *)title screen:(CountScreen *)screen;
- (void)adjustBy:(NSInteger)step;
@end

@interface CountControl : CountTile
@end
@implementation CountControl
- (void)accessibilityIncrement { [self adjustBy:1]; }
- (void)accessibilityDecrement { [self adjustBy:-1]; }
@end

@interface BonusElement : UIAccessibilityElement
@end
@implementation BonusElement
- (void)accessibilityIncrement { [(CountTile *)self.accessibilityContainer adjustBy:1]; }
- (void)accessibilityDecrement { [(CountTile *)self.accessibilityContainer adjustBy:-1]; }
@end

@implementation CountTile {
    UILabel *_name, *_reading;
    BonusElement *_proxy;
}

- (instancetype)initWithTitle:(NSString *)title screen:(CountScreen *)screen {
    if ((self = [super initWithFrame:CGRectZero])) {
        _screen = screen;
        self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        self.layer.cornerRadius = 16;
        _name = label(self, nil, title, 16);
        _reading = label(self, nil, @"", 36);
        _name.textAlignment = _reading.textAlignment = NSTextAlignmentCenter;
        _reading.textColor = UIColor.systemBlueColor;
        self.isAccessibilityElement = [self isKindOfClass:CountControl.class];
        if (!self.isAccessibilityElement) {
            _proxy = [[BonusElement alloc] initWithAccessibilityContainer:self];
            _proxy.isAccessibilityElement = YES;
            self.accessibilityElements = @[_proxy];
        }
        NSObject *element = _proxy ?: (NSObject *)self;
        element.accessibilityLabel = title;
        element.accessibilityTraits = UIAccessibilityTraitAdjustable;
        self.number = 1;
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:screen action:@selector(didTap)]];
    }
    return self;
}

- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    self.accessibilityTraits = UIAccessibilityTraitAdjustable |
        (enabled ? UIAccessibilityTraitNone : UIAccessibilityTraitNotEnabled);
    _reading.textColor = enabled ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
}

- (void)setNumber:(NSInteger)number {
    _number = MAX(0, MIN(2, number));
    _reading.text = @(_number).stringValue;
    NSObject *element = _proxy ?: (NSObject *)self;
    element.accessibilityValue = _reading.text;
}

- (void)adjustBy:(NSInteger)step {
    self.number += step;
    // Count invocations even at either limit. A touch has a separate counter.
    [self.screen didAdjust:_name.text step:step];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width;
    _name.frame = CGRectMake(4, 10, width - 8, 26);
    _reading.frame = CGRectMake(4, 38, width - 8, 48);
    _proxy.accessibilityFrameInContainerSpace = self.bounds;
}
@end

@implementation CountScreen {
    CountTile *_quantity, *_bonus, *_locked;
    UILabel *_title, *_last, *_calls, *_taps, *_callTitle, *_tapTitle;
    UIButton *_shield;
    NSArray<UIButton *> *_actions;
    NSUInteger _callCount, _tapCount;
}

- (UIButton *)button:(NSString *)identifier title:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = identifier;
    button.configuration = UIButtonConfiguration.tintedButtonConfiguration;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _title = label(self.view, nil, @"Adjust counts", 24);
    _last = label(self.view, @"last", @"Idle", 16);
    _last.textAlignment = NSTextAlignmentRight;
    _calls = label(self.view, @"calls", @"0", 18);
    _taps = label(self.view, @"taps", @"0", 18);
    _quantity = [[CountControl alloc] initWithTitle:@"Quantity" screen:self];
    _quantity.accessibilityIdentifier = @"quantity";
    _bonus = [[CountTile alloc] initWithTitle:@"Bonus" screen:self];
    _locked = [[CountControl alloc] initWithTitle:@"Locked" screen:self];
    _locked.accessibilityIdentifier = @"locked";
    _locked.enabled = NO;
    for (CountTile *tile in @[_quantity, _bonus, _locked]) [self.view addSubview:tile];
    _shield = [self button:@"shield" title:@"Covered" action:@selector(didTap)];
    _shield.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    _shield.layer.cornerRadius = 16;
    _shield.hidden = YES;
    _actions = @[
        [self button:@"cover" title:@"Cover" action:@selector(toggleCover:)],
        [self button:@"disable" title:@"Disable" action:@selector(toggleEnabled:)],
        [self button:@"change" title:@"Change value" action:@selector(changeValue)],
        [self button:@"remove" title:@"Remove" action:@selector(togglePresence:)],
    ];
    _callTitle = label(self.view, nil, @"Callbacks", 16);
    _tapTitle = label(self.view, nil, @"Tile taps", 16);
}

- (void)didAdjust:(NSString *)name step:(NSInteger)step {
    _calls.text = @(++_callCount).stringValue;
    _last.text = [name stringByAppendingString:step > 0 ? @" up" : @" down"];
}

- (void)didTap { _taps.text = @(++_tapCount).stringValue; }

- (void)toggleCover:(UIButton *)button {
    _shield.hidden = !_shield.hidden;
    [button setTitle:_shield.hidden ? @"Cover" : @"Uncover" forState:UIControlStateNormal];
}

- (void)toggleEnabled:(UIButton *)button {
    _quantity.enabled = !_quantity.enabled;
    [button setTitle:_quantity.enabled ? @"Disable" : @"Enable" forState:UIControlStateNormal];
}

- (void)changeValue { _quantity.number = (_quantity.number + 1) % 3; }

- (void)togglePresence:(UIButton *)button {
    if (_quantity.superview) [_quantity removeFromSuperview];
    else [self.view insertSubview:_quantity belowSubview:_shield];
    [button setTitle:_quantity.superview ? @"Remove" : @"Restore" forState:UIControlStateNormal];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = CGRectInset(self.view.safeAreaLayoutGuide.layoutFrame, 16, 8);
    if (CGRectIsEmpty(area)) return;
    CGFloat x = area.origin.x, y = area.origin.y + MAX(0, floor((area.size.height - 300) / 4));
    CGFloat w = area.size.width, half = floor(w / 2), pitch = floor((w + 8) / 3);
    _title.frame = CGRectMake(x, y, w - 140, 36);
    _last.frame = CGRectMake(x + w - 140, y, 140, 36);
    _callTitle.frame = CGRectMake(x, y + 39, 88, 30);
    _calls.frame = CGRectMake(x + 90, y + 39, half - 90, 30);
    _tapTitle.frame = CGRectMake(x + half, y + 39, 88, 30);
    _taps.frame = CGRectMake(x + half + 90, y + 39, half - 90, 30);
    _quantity.frame = _shield.frame = CGRectMake(x, y + 80, pitch - 8, 96);
    _bonus.frame = CGRectMake(x + pitch, y + 80, pitch - 8, 96);
    _locked.frame = CGRectMake(x + pitch * 2, y + 80, pitch - 8, 96);
    for (NSUInteger i = 0; i < _actions.count; i++) {
        _actions[i].frame = CGRectMake(x + (half + 4) * (i % 2), y + 192 + 56 * (i / 2), half - 4, 48);
    }
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [CountScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface CountApp : UIResponder <UIApplicationDelegate>
@end
@implementation CountApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(CountApp.class));
    }
}
