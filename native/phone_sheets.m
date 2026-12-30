// Preserve the native sheet, detents, pan, cancel and dismissal. Only
// replace the desktop animator selected for a vertical phone presentation.
#import "presentation_method.h"
#import "display_accessibility.h"

@interface AppsimVerticalSheet : NSObject <UIViewControllerAnimatedTransitioning>
@property(nonatomic, weak) UISheetPresentationController *sheet;
@property(nonatomic, strong) id<UIViewControllerAnimatedTransitioning> fallback;
@end

@implementation AppsimVerticalSheet
- (NSTimeInterval)transitionDuration:(id<UIViewControllerContextTransitioning>)context {
    return context.isAnimated ? 0.45 : 0;
}

- (void)animateTransition:(id<UIViewControllerContextTransitioning>)context {
    UISheetPresentationController *sheet = self.sheet;
    UIViewController *page = sheet.presentedViewController;
    if (!page) {
        [self.fallback animateTransition:context];
        return;
    }
    BOOL presenting = [context viewControllerForKey:UITransitionContextToViewControllerKey] == page;
    UITransitionContextViewKey key = presenting ? UITransitionContextToViewKey : UITransitionContextFromViewKey;
    UIView *view = [context viewForKey:key];
    UIView *host = context.containerView;
    CGRect frame = presenting ? [context finalFrameForViewController:page] : view.frame;
    if (!host || !view || view != sheet.presentedView ||
        (!presenting && [context viewControllerForKey:UITransitionContextFromViewControllerKey] != page) ||
        (view.superview && view.superview != host) || CGRectIsEmpty(frame) || CGRectIsInfinite(frame) ||
        !isfinite(CGRectGetMinY(frame)) || CGRectGetMinY(frame) >= CGRectGetMaxY(host.bounds)) {
        [self.fallback animateTransition:context];
        return;
    }

    if (presenting) {
        view.frame = frame;
        if (!view.superview) [host addSubview:view];
        [view layoutIfNeeded];
    }
    // Animate position in the container, preserving UIKit's corner mask
    // and scale. Changing the transform can shift a restored edge by a point.
    CGPoint resting = view.center;
    CGFloat distance = CGRectGetMaxY(host.bounds) - CGRectGetMinY(view.frame);
    CGPoint lowered = CGPointMake(resting.x, resting.y + distance);
    if (presenting) view.center = lowered;
    UIViewAnimationOptions curve = context.isInteractive ? UIViewAnimationOptionCurveLinear
                                                        : UIViewAnimationOptionCurveEaseOut;
    [UIView animateWithDuration:[self transitionDuration:context] delay:0
                        options:curve | UIViewAnimationOptionAllowUserInteraction animations:^{
        view.center = presenting ? resting : lowered;
    } completion:^(BOOL finished) {
        BOOL committed = !context.transitionWasCancelled;
        if (committed != presenting && view.superview == host) [view removeFromSuperview];
        [context completeTransition:committed];
        // Completion can resolve a custom detent. Only reset a detached
        // view. A mounted sheet already has its new position from UIKit.
        if (!view.superview) view.center = resting;
    }];
}
@end

__attribute__((constructor)) static void installPhoneSheetMotion(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE") || getenv("APPSIM_IPAD")) return;
    @autoreleasepool {
        Class sheets = objc_getClass("UISheetPresentationController");
        Class desktop = objc_getClass("UIViewControllerBuiltinTransitionViewAnimatorIOSMac");
        if (!sheets || !desktop) return;
        SEL select = sel_registerName("_preferredAnimationControllerForTransition:");
        static id (*original)(id, SEL, BOOL);
        original = (void *)presentationHook(sheets, select, "@B",
            ^id(UISheetPresentationController *sheet, BOOL presenting) {
                id animator = original(sheet, select, presenting);
                if (object_getClass(animator) != desktop ||
                    (sheet.presentationStyle != UIModalPresentationPageSheet &&
                     sheet.presentationStyle != UIModalPresentationFormSheet) ||
                    sheet.presentedViewController.modalTransitionStyle != UIModalTransitionStyleCoverVertical ||
                    appsim_reduce_motion() || UIAccessibilityPrefersCrossFadeTransitions())
                    return animator;
                AppsimVerticalSheet *vertical = [AppsimVerticalSheet new];
                vertical.sheet = sheet;
                vertical.fallback = animator;
                return vertical;
            });
    }
}
