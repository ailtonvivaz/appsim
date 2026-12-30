#import <UIKit/UIKit.h>
#include <float.h>
#include <math.h>

// Model the interval in which a scroll consumes a touch despite an unchanged
// content offset. Reading the flag never changes the fixture or advances time.
@interface CoastingScroll : UIScrollView
@property(nonatomic) NSTimeInterval until;
@end

@implementation CoastingScroll
- (BOOL)isDecelerating {
    return self.until > NSProcessInfo.processInfo.systemUptime || [super isDecelerating];
}
@end

@interface ScrollScreen : UIViewController <UIScrollViewDelegate>
@end

@implementation ScrollScreen {
    CoastingScroll *_active, *_hidden, *_outside;
    UIScrollView *_spring;
    UILabel *_accepted, *_peerCount, *_ignored, *_report;
    BOOL _dragged, _overshot, _finished;
}

- (UILabel *)label:(NSString *)name frame:(CGRect)frame {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.accessibilityIdentifier = name;
    label.text = @"0";
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightMedium];
    [self.view addSubview:label];
    return label;
}

- (UIButton *)button:(NSString *)name title:(NSString *)title frame:(CGRect)frame action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.accessibilityIdentifier = name;
    button.frame = frame;
    button.backgroundColor = UIColor.systemIndigoColor;
    button.layer.cornerRadius = 10;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateHighlighted];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (CoastingScroll *)scroll:(CGRect)frame {
    CoastingScroll *scroll = [[CoastingScroll alloc] initWithFrame:frame];
    scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    scroll.contentSize = CGSizeMake(frame.size.width, frame.size.height * 2);
    scroll.showsVerticalScrollIndicator = NO;
    scroll.delaysContentTouches = NO;
    scroll.backgroundColor = UIColor.secondarySystemBackgroundColor;
    return scroll;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    [self.view addSubview:[self button:@"hold" title:@"Hold glide"
        frame:CGRectMake(28, 100, 160, 48) action:@selector(hold)]];
    [self.view addSubview:[self button:@"coast" title:@"Finish glide"
        frame:CGRectMake(206, 100, 160, 48) action:@selector(coast)]];

    _active = [self scroll:CGRectMake(28, 170, 338, 104)];
    [_active addSubview:[self button:@"target" title:@"Apply"
        frame:CGRectMake(16, 24, 240, 56) action:@selector(apply)]];
    [self.view addSubview:_active];
    _accepted = [self label:@"accepted" frame:CGRectMake(299, 194, 52, 56)];
    [self.view addSubview:[self button:@"peer" title:@"Independent action"
        frame:CGRectMake(44, 292, 240, 48) action:@selector(peer)]];
    _peerCount = [self label:@"peer-count" frame:CGRectMake(299, 292, 52, 48)];

    // One sibling is hidden by its parent. The other is attached to the
    // same window but outside its viewport. Neither can consume a tap.
    UIView *hiddenParent = [[UIView alloc] initWithFrame:CGRectMake(28, 350, 338, 80)];
    hiddenParent.hidden = YES;
    _hidden = [self scroll:hiddenParent.bounds];
    [hiddenParent addSubview:_hidden];
    [self.view addSubview:hiddenParent];
    _outside = [self scroll:CGRectMake(28, 1200, 338, 80)];
    [self.view addSubview:_outside];
    [self.view addSubview:[self button:@"exclude" title:@"Glide out of sight"
        frame:CGRectMake(44, 366, 240, 48) action:@selector(exclude)]];
    _ignored = [self label:@"ignored" frame:CGRectMake(299, 366, 52, 48)];

    // A separate stock scroll view exercises UIKit's real rubber band.
    // The delegate publishes nothing until asked after the gesture.
    _spring = [[UIScrollView alloc] initWithFrame:CGRectMake(28, 450, 338, 210)];
    _spring.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _spring.contentSize = CGSizeMake(338, 600);
    _spring.alwaysBounceVertical = YES;
    _spring.showsVerticalScrollIndicator = NO;
    _spring.backgroundColor = UIColor.secondarySystemBackgroundColor;
    _spring.isAccessibilityElement = YES;
    _spring.accessibilityLabel = @"Pull down";
    _spring.accessibilityIdentifier = @"spring";
    _spring.delegate = self;
    UIView *stripe = [[UIView alloc] initWithFrame:CGRectMake(12, 10, 314, 8)];
    stripe.userInteractionEnabled = NO;
    stripe.backgroundColor = UIColor.systemTealColor;
    [_spring addSubview:stripe];
    [self.view addSubview:_spring];
    [self.view addSubview:[self button:@"inspect" title:@"Read gesture"
        frame:CGRectMake(44, 682, 240, 48) action:@selector(inspect)]];
    _report = [self label:@"report" frame:CGRectMake(28, 736, 338, 44)];
}

- (void)hold { _active.until = DBL_MAX; }
- (void)coast { _active.until = NSProcessInfo.processInfo.systemUptime + 0.9; }
- (void)apply {
    if (_active.decelerating) return;
    _accepted.text = @(_accepted.text.integerValue + 1).stringValue;
}
- (void)peer { _peerCount.text = @(_peerCount.text.integerValue + 1).stringValue; }
- (void)exclude {
    _hidden.until = _outside.until = DBL_MAX;
    _ignored.text = @(_hidden.decelerating + _outside.decelerating).stringValue;
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView { _dragged = YES; }
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (_dragged && scrollView.contentOffset.y < -2) _overshot = YES;
}
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    _finished = !decelerate;
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView { _finished = YES; }
- (void)inspect {
    BOOL idle = !_spring.tracking && !_spring.dragging && !_spring.decelerating &&
                fabs(_spring.contentOffset.y) < 0.5;
    _report.text = [NSString stringWithFormat:@"drag %d pull %d end %d idle %d",
                    _dragged, _overshot, _finished, idle];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [ScrollScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface ScrollSettleApp : UIResponder <UIApplicationDelegate>
@end
@implementation ScrollSettleApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ScrollSettleApp.class));
    }
}
