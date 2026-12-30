#import <UIKit/UIKit.h>

static UIColor *rgb(int r, int g, int b) {
    return [UIColor colorWithRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1];
}

static UIView *box(UIView *parent, CGRect frame, UIColor *color) {
    UIView *view = [[UIView alloc] initWithFrame:frame];
    view.backgroundColor = color;
    [parent addSubview:view];
    return view;
}

static UILabel *caption(UIView *parent, CGRect frame, NSString *text, CGFloat size) {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.text = text;
    label.textColor = rgb(24, 36, 58);
    label.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    [parent addSubview:label];
    return label;
}

@interface Dial : UIControl
@end
@implementation Dial {
    UILabel *_reading;
    NSInteger _number;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = rgb(21, 107, 193);
        self.isAccessibilityElement = YES;
        self.accessibilityIdentifier = @"dial";
        self.accessibilityLabel = @"Level";
        self.accessibilityTraits = UIAccessibilityTraitAdjustable;
        _reading = caption(self, self.bounds, @"", 18);
        _reading.textAlignment = NSTextAlignmentCenter;
        _reading.textColor = UIColor.whiteColor;
        _number = 1;
        [self refresh];
    }
    return self;
}
- (void)refresh {
    self.accessibilityValue = @(_number).stringValue;
    _reading.text = [@"Level  " stringByAppendingString:self.accessibilityValue];
}
- (void)accessibilityIncrement { _number++; [self refresh]; }
- (void)accessibilityDecrement { _number--; [self refresh]; }
@end

@interface ClippedScreen : UIViewController
@end
@implementation ClippedScreen {
    UILabel *_last, *_taps;
    UIScrollView *_list;
    NSUInteger _hits;
}

- (UIButton *)button:(NSString *)identifier title:(NSString *)title parent:(UIView *)parent
               frame:(CGRect)frame color:(UIColor *)color {
    UIButton *item = [UIButton buttonWithType:UIButtonTypeCustom];
    item.frame = frame;
    item.backgroundColor = color;
    item.accessibilityIdentifier = identifier;
    item.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [item setTitle:title forState:UIControlStateNormal];
    [item addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:item];
    return item;
}

- (void)record:(NSString *)recipient {
    _last.text = recipient;
    _taps.text = @(++_hits).stringValue;
}
- (void)pressed:(UIControl *)sender {
    if (sender.tag) [_list setContentOffset:CGPointMake(0, sender.tag) animated:NO];
    else [self record:sender.accessibilityIdentifier];
}
- (void)tappedProxy { [self record:@"proxy"]; }

- (UIAccessibilityElement *)element:(NSString *)name host:(UIView *)host
                              frame:(CGRect)frame color:(UIColor *)color {
    UIView *ink = box(host, frame, color);
    ink.userInteractionEnabled = NO;
    UIAccessibilityElement *proxy = [[UIAccessibilityElement alloc] initWithAccessibilityContainer:host];
    proxy.accessibilityIdentifier = name;
    proxy.accessibilityLabel = name.capitalizedString;
    proxy.accessibilityTraits = UIAccessibilityTraitButton;
    proxy.accessibilityFrameInContainerSpace = frame;
    return proxy;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // Fixed portrait geometry keeps every projected frame inside the window,
    // including rows above and below the scroll view's own bounds.
    UIView *page = self.view;
    page.backgroundColor = rgb(245, 248, 252);
    caption(page, CGRectMake(24, 72, 320, 34), @"Clipped targets", 24);
    caption(page, CGRectMake(24, 112, 76, 28), @"Tap", 16);
    _last = caption(page, CGRectMake(100, 112, 146, 28), @"none", 16);
    _last.accessibilityIdentifier = @"last";
    _taps = caption(page, CGRectMake(308, 112, 56, 28), @"0", 16);
    _taps.accessibilityIdentifier = @"taps";
    [self button:@"peer" title:@"Fixed action" parent:page frame:CGRectMake(36, 164, 321, 84)
           color:rgb(110, 62, 159)];

    _list = [[UIScrollView alloc] initWithFrame:CGRectMake(24, 260, 345, 180)];
    _list.accessibilityIdentifier = @"viewport";
    _list.backgroundColor = rgb(220, 228, 239);
    _list.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _list.clipsToBounds = YES;
    _list.showsVerticalScrollIndicator = NO;
    _list.contentSize = CGSizeMake(345, 720);
    [page addSubview:_list];
    [self button:@"above" title:@"Earlier item" parent:_list frame:CGRectMake(12, 96, 321, 48)
           color:rgb(2, 125, 102)];
    Dial *dial = [[Dial alloc] initWithFrame:CGRectMake(12, 240, 321, 72)];
    [dial addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventTouchUpInside];
    [_list addSubview:dial];
    [self button:@"below" title:@"Later item" parent:_list frame:CGRectMake(12, 396, 321, 48)
           color:rgb(170, 63, 74)];
    _list.contentOffset = CGPointMake(0, 186);

    caption(page, CGRectMake(24, 510, 320, 28), @"Nested and virtual elements", 17);
    UIView *mask = box(page, CGRectMake(24, 546, 165, 64), rgb(220, 228, 239));
    mask.clipsToBounds = YES;
    UIView *inner = box(mask, CGRectMake(0, 0, 165, 166), UIColor.clearColor);
    [self button:@"nested" title:@"Nested" parent:inner frame:CGRectMake(0, 46, 165, 72)
           color:rgb(151, 83, 9)];

    // The owner itself clips two virtual proxies. Only the first has visible ink.
    UIView *host = box(page, CGRectMake(204, 546, 165, 64), rgb(220, 228, 239));
    host.clipsToBounds = YES;
    host.isAccessibilityElement = NO;
    host.accessibilityElements = @[
        [self element:@"proxy" host:host frame:CGRectMake(0, 46, 165, 72) color:rgb(9, 119, 143)],
        [self element:@"buried" host:host frame:CGRectMake(0, 128, 165, 38) color:rgb(212, 20, 47)]
    ];
    [host addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tappedProxy)]];

    NSArray *names = @[@"middle", @"upper", @"hidden", @"lower"];
    NSInteger offsets[] = {186, 294, 324, 80};
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *name = names[i];
        UIButton *button = [self button:name title:name.capitalizedString parent:page
            frame:CGRectMake(24 + i * 89, 735, 78, 48) color:rgb(36, 54, 82)];
        button.layer.cornerRadius = 10;
        button.tag = offsets[i];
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
    self.window.rootViewController = [ClippedScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface ClippedApp : UIResponder <UIApplicationDelegate>
@end
@implementation ClippedApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ClippedApp.class));
    }
}
