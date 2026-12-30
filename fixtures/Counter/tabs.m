#import <UIKit/UIKit.h>

static NSArray *rect(CGRect r) {
    return @[@(r.origin.x), @(r.origin.y), @(r.size.width), @(r.size.height)];
}

static NSArray *insets(UIView *view) {
    UIEdgeInsets e = view.safeAreaInsets;
    return @[@(e.top), @(e.left), @(e.bottom), @(e.right)];
}

// Center, left, right, top and bottom. Probe one point inside each edge.
// An overhanging edge and a transparent margin can both miss the bar.
static NSArray *hits(UIWindow *window, UITabBar *bar, CGRect frame) {
    CGFloat x = CGRectGetMidX(frame), y = CGRectGetMidY(frame);
    CGFloat dx = MAX(0, frame.size.width / 2 - 1), dy = MAX(0, frame.size.height / 2 - 1);
    CGPoint points[] = {{x, y}, {x - dx, y}, {x + dx, y}, {x, y - dy}, {x, y + dy}};
    NSMutableArray *result = [NSMutableArray array];
    for (NSUInteger i = 0; i < 5; ++i) {
        UIView *target = !CGRectIsEmpty(frame) && CGRectContainsPoint(window.bounds, points[i])
            ? [window hitTest:points[i] withEvent:nil] : nil;
        [result addObject:@(target == bar || [target isDescendantOfView:bar])];
    }
    return result;
}

// UIKit can render items without exposing a control or symbol image view.
// Only report actual views, in left-to-right order, without inferring slots.
static void measureItems(UIWindow *window, UITabBar *bar, NSMutableDictionary *report) {
    NSMutableArray *buttons = [NSMutableArray array], *icons = [NSMutableArray array];
    NSMutableArray *titles = [NSMutableArray array];
    NSMutableArray<UIView *> *pending = [NSMutableArray arrayWithObject:bar];
    while (pending.count) {
        UIView *view = pending.lastObject;
        [pending removeLastObject];
        if (view.hidden || view.alpha < .01) continue;
        [pending addObjectsFromArray:view.subviews];
        CGRect frame = [view convertRect:view.bounds toView:window];
        if (view == bar || CGRectIsEmpty(frame)) continue;
        if ([view isKindOfClass:UIControl.class] ||
            (view.isAccessibilityElement && (view.accessibilityTraits & UIAccessibilityTraitButton)))
            [buttons addObject:[NSValue valueWithCGRect:frame]];
        if ([view isKindOfClass:UILabel.class] && ((UILabel *)view).text.length)
            [titles addObject:[NSValue valueWithCGRect:frame]];
        if ([view isKindOfClass:UIImageView.class] && ((UIImageView *)view).image.isSymbolImage)
            [icons addObject:[NSValue valueWithCGRect:frame]];
    }
    NSDictionary *groups = @{@"button": buttons, @"icon": icons, @"title": titles};
    for (NSString *name in groups) {
        NSMutableArray *items = groups[name];
        [items sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
            return [@(CGRectGetMidX(a.CGRectValue)) compare:@(CGRectGetMidX(b.CGRectValue))];
        }];
        NSMutableArray *frames = [NSMutableArray array], *tests = [NSMutableArray array];
        for (NSValue *value in items) {
            [frames addObject:rect(value.CGRectValue)];
            [tests addObject:hits(window, bar, value.CGRectValue)];
        }
        report[[name stringByAppendingString:@"s"]] = frames;
        report[[name stringByAppendingString:@"Hits"]] = tests;
    }
}

@interface TabPage : UIViewController
@property(nonatomic) NSUInteger taps;
@property(nonatomic) NSUInteger selections;
@end

@interface TabMeasurement : UILabel
@property(nonatomic, weak) TabPage *page;
@end

@implementation TabMeasurement
// Read at observation time. No timers, forced layout or changes to the bar.
- (NSString *)accessibilityValue {
    UIWindow *window = self.window;
    UITabBarController *tabs = self.page.tabBarController;
    UITabBar *bar = tabs.tabBar;
    UIView *content = self.page.viewIfLoaded;
    if (!window || !bar || tabs.selectedViewController != self.page) return nil;
    CGRect frame = [bar convertRect:bar.bounds toView:window];
    CGRect visible = CGRectIntersection(window.bounds, frame);
    if (CGRectIsNull(visible)) visible = CGRectZero;
    NSMutableArray *selections = [NSMutableArray array], *taps = [NSMutableArray array];
    for (TabPage *page in tabs.viewControllers) {
        [selections addObject:@(page.selections)];
        [taps addObject:@(page.taps)];
    }
    NSMutableDictionary *report = [@{
        @"selected": @(tabs.selectedIndex), @"selections": selections, @"taps": taps,
        @"window": rect(window.bounds), @"windowInsets": insets(window),
        @"bar": rect(frame), @"barInsets": insets(bar), @"barHits": hits(window, bar, frame),
        @"visibleBar": rect(visible), @"visibleBarHits": hits(window, bar, visible),
        @"content": rect([content convertRect:content.bounds toView:window]),
        @"contentInsets": insets(content),
        @"safeContent": rect([content convertRect:content.safeAreaLayoutGuide.layoutFrame toView:window])
    } mutableCopy];
    CGSize fit = [bar sizeThatFits:window.bounds.size];
    report[@"fit"] = @[@(fit.width), @(fit.height)];
    report[@"intrinsic"] = @[@(bar.intrinsicContentSize.width), @(bar.intrinsicContentSize.height)];
    report[@"bounds"] = rect(bar.bounds);
    report[@"gamut"] = @(window.traitCollection.displayGamut);
    // A caller-specified alignment rectangle is independent of the one
    // that UIKit computes when the tab changes the symbol configuration.
    UIEdgeInsets custom = UIEdgeInsetsMake(1, 2, 3, 4);
    UIImage *source = self.page.tabBarItem.image;
    UIImage *modified = [source imageWithAlignmentRectInsets:custom];
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:18
        weight:UIImageSymbolWeightMedium scale:UIImageSymbolScaleLarge];
    UIImage *derived = [modified imageByApplyingSymbolConfiguration:configuration];
    BOOL preserved = derived && UIEdgeInsetsEqualToEdgeInsets(derived.alignmentRectInsets, custom);
    report[@"customInsets"] = @(preserved);
    measureItems(window, bar, report);
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
}
@end

@implementation TabPage
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *name = [UILabel new];
    name.text = self.title;
    name.accessibilityIdentifier = [@"screen." stringByAppendingString:self.title.lowercaseString];
    UIButton *action = [UIButton buttonWithType:UIButtonTypeSystem];
    action.accessibilityIdentifier = [@"action." stringByAppendingString:self.title.lowercaseString];
    [action setTitle:@"Count tap" forState:UIControlStateNormal];
    [action addTarget:self action:@selector(count:) forControlEvents:UIControlEventTouchUpInside];
    TabMeasurement *measurement = [TabMeasurement new];
    measurement.page = self;
    measurement.text = @"Tab geometry";
    measurement.accessibilityIdentifier = @"tabs.metrics";
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[name, action, measurement]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *area = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:area.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:area.centerYAnchor]
    ]];
}

- (void)count:(UIButton *)sender {
    self.taps++;
    [sender setTitle:[NSString stringWithFormat:@"Taps %lu", (unsigned long)self.taps]
            forState:UIControlStateNormal];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate, UITabBarControllerDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UITabBarController *tabs = [UITabBarController new];
    NSMutableArray *pages = [NSMutableArray array];
    for (NSArray *pair in @[@[@"Home", @"house"], @[@"Saved", @"bookmark"], @[@"Settings", @"gearshape"]]) {
        TabPage *page = [TabPage new];
        page.title = pair[0];
        page.tabBarItem = [[UITabBarItem alloc] initWithTitle:page.title
            image:[UIImage systemImageNamed:pair[1]] tag:pages.count];
        page.tabBarItem.accessibilityIdentifier = [@"tab." stringByAppendingString:page.title.lowercaseString];
        [pages addObject:page];
    }
    tabs.viewControllers = pages;
    tabs.delegate = self;
    self.window.rootViewController = tabs;
    [self.window makeKeyAndVisible];
}

- (void)tabBarController:(UITabBarController *)tabs didSelectViewController:(UIViewController *)controller {
    ((TabPage *)controller).selections++;
}
@end

@interface TabsApp : UIResponder <UIApplicationDelegate>
@end
@implementation TabsApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(TabsApp.class));
    }
}
