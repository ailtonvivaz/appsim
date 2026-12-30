#import <UIKit/UIKit.h>

static UIButton *button(NSString *identifier, NSString *title) {
    UIButton *control = [UIButton buttonWithType:UIButtonTypeSystem];
    control.accessibilityIdentifier = identifier;
    [control setTitle:title forState:UIControlStateNormal];
    [control.heightAnchor constraintEqualToConstant:46].active = YES;
    [control.widthAnchor constraintEqualToConstant:180].active = YES;
    return control;
}

static UIStackView *column(UIView *view, NSArray<UIView *> *items) {
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:items];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:stack];
    [stack.centerXAnchor constraintEqualToAnchor:view.centerXAnchor].active = YES;
    return stack;
}

@interface PresentationScreen : UIViewController
@end

@implementation PresentationScreen {
    UILabel *_receipt;
    NSUInteger _events, _shares, _encodedShares;
}

- (void)record:(NSString *)event {
    _receipt.text = [NSString stringWithFormat:@"%lu %@", (unsigned long)++_events, event];
}

- (UIButton *)trigger:(NSString *)name title:(NSString *)title action:(SEL)action {
    UIButton *control = button(name, title);
    [control setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    control.backgroundColor = [UIColor colorWithRed:.09 green:.26 blue:.38 alpha:1];
    control.layer.cornerRadius = 12;
    if (action) [control addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return control;
}

- (UIAction *)option:(NSString *)name title:(NSString *)title {
    __weak PresentationScreen *screen = self;
    UIAction *option = [UIAction actionWithTitle:title image:nil identifier:name handler:^(UIAction *action) {
        [screen record:action.identifier];
    }];
    option.accessibilityIdentifier = name;
    return option;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // The dark, flat backdrop makes an in-phone light panel observable in
    // the captured pixels independently of its accessibility representation.
    self.view.backgroundColor = [UIColor colorWithRed:.04 green:.12 blue:.19 alpha:1];
    _receipt = [UILabel new];
    _receipt.accessibilityIdentifier = @"receipt";
    _receipt.textColor = UIColor.whiteColor;
    _receipt.text = @"0 idle";
    UIButton *menu = [self trigger:@"menu" title:@"Choose a size" action:NULL];
    menu.menu = [UIMenu menuWithTitle:@"" children:@[
        [self option:@"menu.first" title:@"Small"],
        [self option:@"menu.second" title:@"Large"]
    ]];
    menu.showsMenuAsPrimaryAction = YES;

    UIDatePicker *date = [UIDatePicker new];
    date.accessibilityIdentifier = @"date";
    date.datePickerMode = UIDatePickerModeDate;
    date.preferredDatePickerStyle = UIDatePickerStyleCompact;
    date.locale = [NSLocale localeWithLocaleIdentifier:@"en_US"];
    NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    date.calendar = calendar;
    date.timeZone = calendar.timeZone;
    date.date = [calendar dateWithEra:1 year:2032 month:5 day:12 hour:12 minute:0 second:0 nanosecond:0];
    [date addTarget:self action:@selector(changed:) forControlEvents:UIControlEventValueChanged];

    UIStackView *stack = column(self.view, @[
        _receipt,
        [self trigger:@"alert" title:@"Two choices" action:@selector(alert:)],
        [self trigger:@"choices" title:@"Three choices" action:@selector(alert:)],
        [self trigger:@"sheet" title:@"Show actions" action:@selector(alert:)],
        menu,
        [self trigger:@"page" title:@"Show a page" action:@selector(page)],
        [self trigger:@"share" title:@"Share text" action:@selector(share:)],
        date,
        [self trigger:@"share.bytes" title:@"Share bytes" action:@selector(share:)]
    ]);
    [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:20].active = YES;
}

- (void)changed:(UIDatePicker *)date {
    NSDateComponents *parts = [date.calendar components:NSCalendarUnitYear | NSCalendarUnitMonth |
                               NSCalendarUnitDay fromDate:date.date];
    [self record:[NSString stringWithFormat:@"date.%04ld-%02ld-%02ld", (long)parts.year,
                  (long)parts.month, (long)parts.day]];
}

- (UIAlertAction *)choice:(NSString *)name title:(NSString *)title style:(UIAlertActionStyle)style {
    __weak PresentationScreen *screen = self;
    UIAlertAction *option = [UIAlertAction actionWithTitle:title style:style handler:^(UIAlertAction *action) {
        [screen record:name];
    }];
    option.accessibilityIdentifier = name;
    return option;
}

- (void)alert:(UIButton *)sender {
    NSString *kind = sender.accessibilityIdentifier;
    BOOL sheet = [kind isEqual:@"sheet"];
    UIAlertController *panel = [UIAlertController alertControllerWithTitle:sender.currentTitle
        message:@"Pick one option." preferredStyle:sheet ? UIAlertControllerStyleActionSheet : UIAlertControllerStyleAlert];
    if (sheet) {
        [panel addAction:[self choice:@"sheet.first" title:@"Duplicate" style:UIAlertActionStyleDefault]];
        [panel addAction:[self choice:@"sheet.second" title:@"Remove" style:UIAlertActionStyleDestructive]];
        [panel addAction:[self choice:@"sheet.cancel" title:@"Cancel" style:UIAlertActionStyleCancel]];
        panel.popoverPresentationController.sourceView = sender;
        panel.popoverPresentationController.sourceRect = sender.bounds;
    } else if ([kind isEqual:@"choices"]) {
        [panel addAction:[self choice:@"choices.first" title:@"Pine" style:UIAlertActionStyleDefault]];
        [panel addAction:[self choice:@"choices.second" title:@"Cedar" style:UIAlertActionStyleDefault]];
        [panel addAction:[self choice:@"choices.third" title:@"Maple" style:UIAlertActionStyleDefault]];
    } else {
        [panel addAction:[self choice:@"alert.left" title:@"Later" style:UIAlertActionStyleCancel]];
        [panel addAction:[self choice:@"alert.right" title:@"Confirm" style:UIAlertActionStyleDefault]];
    }
    [self presentViewController:panel animated:YES completion:nil];
}

- (void)page {
    UIViewController *page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationPageSheet;
    page.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.mediumDetent];
    page.sheetPresentationController.prefersGrabberVisible = YES;
    page.view.backgroundColor = UIColor.systemBackgroundColor;
    page.view.accessibilityIdentifier = @"page.panel";
    UILabel *result = [UILabel new];
    result.accessibilityIdentifier = @"page.count";
    result.text = @"0";
    UIButton *apply = button(@"page.apply", @"Add one");
    UIButton *dismiss = button(@"page.dismiss", @"Done");
    __block NSUInteger count = 0;
    [apply addAction:[UIAction actionWithHandler:^(UIAction *action) {
        result.text = @(++count).stringValue;
    }] forControlEvents:UIControlEventTouchUpInside];
    __weak PresentationScreen *screen = self;
    [dismiss addAction:[UIAction actionWithHandler:^(UIAction *action) {
        [screen dismissViewControllerAnimated:YES completion:^{
            [screen record:[@"page.dismiss." stringByAppendingString:@(count).stringValue]];
        }];
    }] forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = column(page.view, @[result, apply, dismiss]);
    [stack.centerYAnchor constraintEqualToAnchor:page.view.centerYAnchor].active = YES;
    [self presentViewController:page animated:YES completion:nil];
}

- (void)share:(UIButton *)sender {
    // Never send any data to a real sharing service or read a host board,
    // including when this probe is accidentally launched outside the engine.
    Class local = NSClassFromString(@"AppsimMemoryBoard");
    if (!local || !NSClassFromString(@"AppSimShareItem") ||
        ![UIPasteboard.generalPasteboard isKindOfClass:local]) {
        [self record:@"share.unavailable"];
        return;
    }
    BOOL encoded = [sender.accessibilityIdentifier isEqual:@"share.bytes"];
    id payload;
    if (encoded) {
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(60, 100)];
        UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            [UIColor.magentaColor setFill];
            [context fillRect:CGRectMake(0, 0, 60, 100)];
        }];
        switch (++_encodedShares % 3) {
            case 1: payload = UIImagePNGRepresentation(image); break;
            case 2: payload = UIImageJPEGRepresentation(image, .9); break;
            default: payload = [UIImagePNGRepresentation(image) subdataWithRange:NSMakeRange(0, 16)]; break;
        }
    } else {
        payload = [NSString stringWithFormat:@"Phone note %lu", (unsigned long)++_shares];
    }
    NSString *save = @"com.apple.DocumentManagerUICore.SaveToFiles";
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[payload] applicationActivities:nil];
    if (!encoded) share.excludedActivityTypes = @[save];
    share.popoverPresentationController.sourceView = sender;
    share.popoverPresentationController.sourceRect = sender.bounds;
    __weak PresentationScreen *screen = self;
    share.completionWithItemsHandler = ^(UIActivityType type, BOOL success, NSArray *items, NSError *error) {
        if (encoded && [type isEqual:save]) {
            [screen record:success && !error ? @"share.saved" : @"share.unexpected"];
            return;
        }
        UIPasteboard *board = UIPasteboard.generalPasteboard;
        BOOL copied = success && !error && [type isEqual:UIActivityTypeCopyToPasteboard] &&
                      [board isKindOfClass:local] && [board.string isEqual:payload];
        [screen record:copied ? @"share.copied" : @"share.unexpected"];
    };
    [self presentViewController:share animated:YES completion:nil];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [PresentationScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface PresentationApp : UIResponder <UIApplicationDelegate>
@end
@implementation PresentationApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(PresentationApp.class));
    }
}
