#import <UIKit/UIKit.h>

typedef struct {
    NSString *__unsafe_unretained key;
    NSString *__unsafe_unretained title;
    BOOL (*read)(void);
    NSNotificationName const __strong *notification;
} Status;

static const Status statuses[] = {
    {@"voice_over", @"VoiceOver", UIAccessibilityIsVoiceOverRunning,
        &UIAccessibilityVoiceOverStatusDidChangeNotification},
    {@"switch_control", @"Switch Control", UIAccessibilityIsSwitchControlRunning,
        &UIAccessibilitySwitchControlStatusDidChangeNotification},
    {@"assistive_touch", @"AssistiveTouch", UIAccessibilityIsAssistiveTouchRunning,
        &UIAccessibilityAssistiveTouchStatusDidChangeNotification},
    {@"speak_screen", @"Speak Screen", UIAccessibilityIsSpeakScreenEnabled,
        &UIAccessibilitySpeakScreenStatusDidChangeNotification},
    {@"speak_selection", @"Speak Selection", UIAccessibilityIsSpeakSelectionEnabled,
        &UIAccessibilitySpeakSelectionStatusDidChangeNotification},
    {@"guided_access", @"Guided Access", UIAccessibilityIsGuidedAccessEnabled,
        &UIAccessibilityGuidedAccessStatusDidChangeNotification},
    {@"invert_colors", @"Invert Colors", UIAccessibilityIsInvertColorsEnabled,
        &UIAccessibilityInvertColorsStatusDidChangeNotification},
    {@"grayscale", @"Grayscale", UIAccessibilityIsGrayscaleEnabled,
        &UIAccessibilityGrayscaleStatusDidChangeNotification},
};
enum { Count = sizeof(statuses) / sizeof(statuses[0]) };

static UILabel *label(UIView *parent, NSString *name, NSString *text, CGFloat size) {
    UILabel *result = [UILabel new];
    result.accessibilityIdentifier = name;
    result.text = text;
    result.font = [UIFont systemFontOfSize:size weight:UIFontWeightMedium];
    result.adjustsFontSizeToFitWidth = YES;
    result.minimumScaleFactor = .75;
    [parent addSubview:result];
    return result;
}

@interface StatusRow : UIView
- (instancetype)initWithStatus:(const Status *)status;
- (void)show:(BOOL)enabled notified:(BOOL)notified;
@end

@implementation StatusRow {
    UIView *_marker;
    UILabel *_name, *_reading, *_changes;
    NSUInteger _changesSeen, _notifications;
    BOOL _initialRead, _lastNotified;
}

- (instancetype)initWithStatus:(const Status *)status {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        self.layer.cornerRadius = 14;
        _marker = [UIView new];
        _marker.isAccessibilityElement = YES;
        _marker.accessibilityTraits = UIAccessibilityTraitImage;
        _marker.accessibilityLabel = [status->title stringByAppendingString:@" indicator"];
        _marker.accessibilityIdentifier = [status->key stringByAppendingString:@"_marker"];
        [self addSubview:_marker];
        _name = label(self, nil, status->title, 17);
        _reading = label(self, status->key, @"", 17);
        _changes = label(self, [status->key stringByAppendingString:@"_changes"], @"0", 16);
        _changes.textColor = UIColor.secondaryLabelColor;
        _changes.textAlignment = NSTextAlignmentRight;
        _changes.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightRegular];
    }
    return self;
}

- (void)show:(BOOL)enabled notified:(BOOL)notified {
    _reading.text = enabled ? @"On" : @"Off";
    _marker.accessibilityValue = _reading.text;
    _marker.layer.cornerRadius = enabled ? 12 : 4;
    _marker.backgroundColor = enabled
        ? [UIColor colorWithRed:15/255.0 green:152/255.0 blue:117/255.0 alpha:1]
        : [UIColor colorWithRed:149/255.0 green:161/255.0 blue:180/255.0 alpha:1];
    if (!_initialRead) {
        _initialRead = YES;
        _lastNotified = enabled;
    }
    if (notified) {
        _notifications++;
        // The platform can repeat an invert-colors notification without
        // changing the getter. Keep the raw count and each transition.
        if (_lastNotified != enabled) _changesSeen++;
        _lastNotified = enabled;
        _changes.text = @(_changesSeen).stringValue;
        _changes.accessibilityValue = _reading.text;
    }
    _reading.accessibilityValue = @(_notifications).stringValue;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    _marker.frame = CGRectMake(14, floor((h - 24) / 2), 24, 24);
    _name.frame = CGRectMake(52, 0, w - 166, h);
    _reading.frame = CGRectMake(w - 102, 0, 48, h);
    _changes.frame = CGRectMake(w - 54, 0, 36, h);
}
@end

@interface StatusScreen : UIViewController
@end
@implementation StatusScreen {
    UILabel *_heading, *_legend, *_actions, *_total;
    UIButton *_voiceAction;
    StatusRow *_rows[Count];
    NSUInteger _activations;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _heading = label(self.view, nil, @"Accessibility", 26);
    _legend = label(self.view, nil, @"State · Changes", 15);
    _legend.textAlignment = NSTextAlignmentRight;
    _legend.textColor = UIColor.secondaryLabelColor;
    _actions = label(self.view, nil, @"Actions", 16);
    _total = label(self.view, @"activations", @"0", 17);
    _voiceAction = [UIButton buttonWithType:UIButtonTypeSystem];
    _voiceAction.accessibilityIdentifier = @"voice_action";
    _voiceAction.configuration = UIButtonConfiguration.filledButtonConfiguration;
    [_voiceAction setTitle:@"Mark as read" forState:UIControlStateNormal];
    [_voiceAction addTarget:self action:@selector(mark) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_voiceAction];
    for (NSUInteger i = 0; i < Count; i++) {
        _rows[i] = [[StatusRow alloc] initWithStatus:&statuses[i]];
        [self.view addSubview:_rows[i]];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refresh:)
            name:*statuses[i].notification object:nil];
    }
    [self refresh:nil];
}

- (void)refresh:(NSNotification *)event {
    for (NSUInteger i = 0; i < Count; i++) {
        BOOL notified = [event.name isEqual:*statuses[i].notification];
        [_rows[i] show:statuses[i].read() notified:notified];
    }
    _voiceAction.hidden = !UIAccessibilityIsVoiceOverRunning();
}

- (void)mark { _total.text = @(++_activations).stringValue; }

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = CGRectInset(self.view.safeAreaLayoutGuide.layoutFrame, 16, 8);
    if (CGRectIsEmpty(area)) return;
    CGFloat x = area.origin.x, y = area.origin.y, w = area.size.width;
    _heading.frame = CGRectMake(x, y, w - 136, 40);
    _legend.frame = CGRectMake(x + w - 136, y, 136, 40);
    NSUInteger columns = w > area.size.height ? 2 : 1;
    NSUInteger rows = Count / columns;
    CGFloat pitch = floor((area.size.height - 106) / rows);
    CGFloat width = floor((w + 12) / columns);
    for (NSUInteger i = 0; i < Count; i++) {
        _rows[i].frame = CGRectMake(x + width * (i / rows), y + 48 + pitch * (i % rows),
                                    width - 12, pitch - 7);
    }
    CGFloat bottom = CGRectGetMaxY(area) - 48;
    _actions.frame = CGRectMake(x + 8, bottom, 78, 48);
    _total.frame = CGRectMake(x + 86, bottom, 52, 48);
    _voiceAction.frame = CGRectMake(x + w - 170, bottom, 170, 48);
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [StatusScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface StatusApp : UIResponder <UIApplicationDelegate>
@end
@implementation StatusApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(StatusApp.class));
    }
}
