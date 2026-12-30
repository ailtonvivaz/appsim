#import <UIKit/UIKit.h>

// Report in physical pixels so a one-pixel gap is visible even to clients
// whose accessibility frames are rounded to whole points.
@interface MeasuredLabel : UILabel
@property(nonatomic, strong) UILayoutGuide *baseline;
@end

@implementation MeasuredLabel
- (NSString *)accessibilityLabel {
    if (!self.window) return self.text;
    CGFloat scale = self.traitCollection.displayScale;
    CGRect frame = [self convertRect:self.bounds toView:self.window];
    CGSize fit = [self sizeThatFits:CGSizeMake(frame.size.width, CGFLOAT_MAX)];
    return [NSString stringWithFormat:@"%.0f,%.0f,%.0f,%.0f,%.0f",
            frame.origin.y * scale, frame.size.height * scale, fit.height * scale,
            self.intrinsicContentSize.height * scale, self.baseline.layoutFrame.origin.y * scale];
}
@end

@interface LabelPage : UIViewController
@end

@implementation LabelPage
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.whiteColor;
    NSMutableArray<UIFont *> *fonts = [NSMutableArray array];
    for (int size = 9; size <= 22; ++size) [fonts addObject:[UIFont systemFontOfSize:size]];
    for (NSString *style in @[UIFontTextStyleCaption2, UIFontTextStyleCaption1, UIFontTextStyleFootnote,
                              UIFontTextStyleSubheadline, UIFontTextStyleCallout, UIFontTextStyleBody,
                              UIFontTextStyleHeadline, UIFontTextStyleTitle3, UIFontTextStyleTitle2])
        [fonts addObject:[UIFont preferredFontForTextStyle:style]];
    [fonts addObject:[UIFont systemFontOfSize:10 weight:UIFontWeightMedium]];
    [fonts addObject:[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold]];

    for (int column = 0; column < 2; ++column) {
        UIStackView *stack = [UIStackView new];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = column ? 0 : 4;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:18 + 180 * column],
            [stack.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:66],
            [stack.widthAnchor constraintEqualToConstant:156]
        ]];
        for (NSUInteger i = 0; i < fonts.count; ++i) {
            MeasuredLabel *label = [MeasuredLabel new];
            label.font = fonts[i];
            label.text = @"Abg 09";
            label.textColor = UIColor.blackColor;
            label.numberOfLines = column ? 1 : i % 3;
            label.accessibilityIdentifier = [NSString stringWithFormat:@"label.%d.%lu", column, (unsigned long)i];
            [stack addArrangedSubview:label];
            if (column) [label.heightAnchor constraintEqualToConstant:30].active = YES;

            UILayoutGuide *guide = [UILayoutGuide new];
            label.baseline = guide;
            [label addLayoutGuide:guide];
            [NSLayoutConstraint activateConstraints:@[
                [guide.topAnchor constraintEqualToAnchor:label.firstBaselineAnchor],
                [guide.leadingAnchor constraintEqualToAnchor:label.leadingAnchor],
                [guide.widthAnchor constraintEqualToConstant:1],
                [guide.heightAnchor constraintEqualToConstant:1]
            ]];
        }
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
    self.window.rootViewController = [LabelPage new];
    [self.window makeKeyAndVisible];
}
@end

@interface LabelApp : UIResponder <UIApplicationDelegate>
@end
@implementation LabelApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(LabelApp.class));
    }
}
