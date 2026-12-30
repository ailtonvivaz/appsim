#import <UIKit/UIKit.h>

static UILabel *label(NSString *name, NSString *value) {
    UILabel *item = [UILabel new];
    item.accessibilityIdentifier = name;
    item.text = value;
    item.font = [UIFont systemFontOfSize:21 weight:UIFontWeightMedium];
    item.textAlignment = NSTextAlignmentCenter;
    return item;
}

static UIButton *button(NSString *name, NSString *title, id owner, SEL action) {
    UIButton *item = [UIButton buttonWithType:UIButtonTypeCustom];
    item.accessibilityIdentifier = name;
    item.backgroundColor = [UIColor colorWithRed:.10 green:.32 blue:.53 alpha:1];
    item.layer.cornerRadius = 14;
    [item setTitle:title forState:UIControlStateNormal];
    [item addTarget:owner action:action forControlEvents:UIControlEventTouchUpInside];
    return item;
}

static NSArray *boundsInWindow(UIView *view) {
    CGRect frame = [view convertRect:view.bounds toView:view.window];
    return @[@(lround(frame.origin.x)), @(lround(frame.origin.y)),
             @(lround(frame.size.width)), @(lround(frame.size.height))];
}

// Give the client a measured starting point on the real navigation bar,
// independently of how the system exposes its title to accessibility.
@interface Stripe : UIView
@property(nonatomic, weak) UINavigationController *stack;
@end
@implementation Stripe
- (instancetype)init {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.isAccessibilityElement = YES;
        self.accessibilityIdentifier = @"marker";
        self.accessibilityLabel = @"Position strip";
        self.backgroundColor = [UIColor colorWithRed:.94 green:.27 blue:.11 alpha:1];
        self.userInteractionEnabled = NO;
    }
    return self;
}
- (NSString *)accessibilityValue {
    if (!self.window || !self.stack) return nil;
    NSDictionary *report = @{@"bar":boundsInWindow(self.stack.navigationBar),
                             @"page":boundsInWindow(self.stack.view)};
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:nil];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
@end

@interface TransitionMenu : UIViewController
@property(nonatomic, readonly) NSUInteger confirmations;
- (void)accept;
@end

@interface ReviewPage : UIViewController
@property(nonatomic, weak) TransitionMenu *menu;
@property(nonatomic, copy) NSString *sizeName;
@end
@implementation ReviewPage {
    Stripe *_stripe;
    UILabel *_heading, *_pending;
    UIButton *_confirm;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Review";
    self.view.backgroundColor = UIColor.whiteColor;
    _stripe = [Stripe new];
    _heading = label(@"title", self.sizeName);
    _pending = label(@"pending", @(self.menu.confirmations).stringValue);
    _confirm = button(@"confirm", @"Apply once", self, @selector(confirm:));
    for (UIView *view in @[_stripe, _heading, _pending, _confirm]) [self.view addSubview:view];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Resolve a shorter detent after UIKit selected an initial large frame.
    if ([self.sizeName isEqual:@"Custom"]) {
        UISheetPresentationControllerDetent *height = [UISheetPresentationControllerDetent
            customDetentWithIdentifier:@"review"
            resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
                return MIN(context.maximumDetentValue, 310);
            }];
        self.navigationController.sheetPresentationController.detents = @[height];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    _stripe.stack = self.navigationController;
    CGFloat top = self.view.safeAreaInsets.top + 14;
    CGFloat width = self.view.bounds.size.width;
    _stripe.frame = CGRectMake(36, top, width - 72, 18);
    _heading.frame = CGRectMake(24, top + 40, width - 48, 38);
    _pending.frame = CGRectMake(24, top + 88, width - 48, 38);
    _confirm.frame = CGRectMake(48, top + 148, width - 96, 52);
}

- (void)confirm:(UIButton *)sender {
    sender.enabled = NO;
    [self.menu accept];
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@implementation TransitionMenu {
    UILabel *_count;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Drafts";
    self.view.backgroundColor = [UIColor colorWithRed:.05 green:.13 blue:.21 alpha:1];
    NSArray *buttons = @[button(@"medium", @"Review half page", self, @selector(open:)),
                         button(@"large", @"Review full page", self, @selector(open:)),
                         button(@"push", @"Open detail", self, @selector(push)),
                         button(@"custom", @"Review short page", self, @selector(open:))];
    for (NSUInteger index = 0; index < buttons.count; index++) {
        UIButton *item = buttons[index];
        item.frame = CGRectMake(42, 174 + index * 68, 310, 52);
        [self.view addSubview:item];
    }
    _count = label(@"count", @"0");
    _count.frame = CGRectMake(42, 458, 310, 44);
    _count.textColor = UIColor.whiteColor;
    [self.view addSubview:_count];
}

- (void)accept { _count.text = @(++_confirmations).stringValue; }

- (void)open:(UIButton *)sender {
    BOOL large = ![sender.accessibilityIdentifier isEqual:@"medium"];
    ReviewPage *page = [ReviewPage new];
    page.menu = self;
    page.sizeName = sender.accessibilityIdentifier.capitalizedString;
    UINavigationController *stack = [[UINavigationController alloc] initWithRootViewController:page];
    stack.modalPresentationStyle = UIModalPresentationPageSheet;
    stack.sheetPresentationController.detents = @[large ? UISheetPresentationControllerDetent.largeDetent
                                                       : UISheetPresentationControllerDetent.mediumDetent];
    stack.sheetPresentationController.prefersGrabberVisible = YES;
    stack.view.accessibilityIdentifier = @"sheet";
    [self presentViewController:stack animated:YES completion:nil];
}

- (void)push {
    UIViewController *page = [UIViewController new];
    page.title = @"Details";
    page.view.backgroundColor = UIColor.whiteColor;
    UILabel *detail = label(@"detail", @"Track listing");
    detail.frame = CGRectMake(60, 216, 270, 48);
    [page.view addSubview:detail];
    Stripe *stripe = [Stripe new];
    stripe.stack = self.navigationController;
    stripe.frame = CGRectMake(36, 172, 18, 542);
    [page.view addSubview:stripe];
    [self.navigationController pushViewController:page animated:YES];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [[UINavigationController alloc]
        initWithRootViewController:[TransitionMenu new]];
    [self.window makeKeyAndVisible];
}
@end

@interface TransitionsApp : UIResponder <UIApplicationDelegate>
@end
@implementation TransitionsApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(TransitionsApp.class));
    }
}
