#import "permission_requests.h"
#import "prompt_locale.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <stdatomic.h>

// The request layer owns policy, persistence and app completions. A prompt
// only presents a choice and returns it on the main queue.
typedef void (^PromptAnswer)(NSString *choice);

// The fixture applications check this runtime class before exercising any
// guarded API. Keep its name stable even when changing the presentation.
@interface AppSimAsk : NSObject
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) NSString *kind;
@property(nonatomic, strong) NSMutableArray<PromptAnswer> *answers;
@property(nonatomic) BOOL choosingContacts;
@end
@implementation AppSimAsk
@end

static NSMutableArray<AppSimAsk *> *pending;
static UIWindow *promptWindow;
static atomic_bool inactive;

static NSString *bundleText(NSString *key) {
    id text = key ? [NSBundle.mainBundle objectForInfoDictionaryKey:key] : nil;
    return [text isKindOfClass:NSString.class] && [text length] ? text : nil;
}

NSString *ask_reason(NSString *key, NSString *kind) {
    if ([key isEqual:@"notifications"]) {
        return @"Notifications may include alerts, sounds, and icon badges. "
               @"These can be configured in Settings.";
    }
    if ([key isEqual:@"calendar"]) {
        NSString *full = bundleText(@"NSCalendarsFullAccessUsageDescription");
        if ([kind isEqual:@"add"]) return bundleText(@"NSCalendarsWriteOnlyAccessUsageDescription") ?: full;
        return full ?: ([kind isEqual:@"old"] ? bundleText(@"NSCalendarsUsageDescription") : nil);
    }
    if ([key isEqual:@"reminders"]) {
        return bundleText(@"NSRemindersFullAccessUsageDescription") ?:
            ([kind isEqual:@"old"] ? bundleText(@"NSRemindersUsageDescription") : nil);
    }
    if ([key isEqual:@"location"]) {
        NSString *foreground = bundleText(@"NSLocationWhenInUseUsageDescription");
        if (!kind) return foreground;
        NSString *background = bundleText(@"NSLocationAlwaysAndWhenInUseUsageDescription");
        if (!foreground || !background) return nil;
        return [kind isEqual:@"upgrade"] ? background : foreground;
    }
    NSDictionary *keys = @{
        @"camera": @"NSCameraUsageDescription",
        @"microphone": @"NSMicrophoneUsageDescription",
        @"photos": @"NSPhotoLibraryUsageDescription",
        @"photos-add": @"NSPhotoLibraryAddUsageDescription",
        @"contacts": @"NSContactsUsageDescription",
        @"motion": @"NSMotionUsageDescription",
        @"speech": @"NSSpeechRecognitionUsageDescription",
        @"tracking": @"NSUserTrackingUsageDescription"
    };
    return bundleText(keys[key]);
}

// A button row holds display text, accessibility suffix and the decision.
// Only the display text changes with the language. An empty decision
// advances to the second contacts screen without consuming the request.
static NSDictionary *promptText(AppSimAsk *request) {
    NSString *key = request.key;
    NSString *name = bundleText(@"CFBundleDisplayName") ?: bundleText(@"CFBundleName")
        ?: NSProcessInfo.processInfo.processName;
    NSString *reason = ask_reason(key, request.kind) ?: @"";
    NSArray *deny = @[@"Don’t Allow", @"deny", @"denied"];
    NSArray *allow = @[@"Allow", @"allow", @"granted"];
    NSArray *buttons = @[deny, allow];
    BOOL staged = NO;
    BOOL add = [request.kind isEqual:@"add"];
    NSDictionary *services = @{
        @"camera": @[@"Camera", @"access your camera"],
        @"microphone": @[@"Microphone", @"access your microphone"],
        @"photos": @[@"Photos", @"access your photo library"],
        @"photos-add": @[@"PhotosAdd", @"add photos and videos to your photo library"],
        @"contacts": @[@"AddressBook", @"access your contacts"],
        @"calendar": @[@"Calendar", add ? @"add events to your calendar" : @"access your calendar"],
        @"reminders": @[@"Reminders", @"access your reminders"],
        @"motion": @[@"Motion", @"access your motion and fitness activity"],
        @"speech": @[@"SpeechRecognition", @"access what is said using speech recognition"],
        @"tracking": @[@"UserTracking", @"track your activity across other companies’ apps and websites"]
    };
    NSArray *service = services[key];
    NSString *action = service.lastObject;
    NSString *title = nil;
    if ([key isEqual:@"photos"]) {
        staged = YES;
        buttons = @[@[@"Select Photos", @"limited", @"limited"],
                    @[@"Allow Full Access", @"allow", @"granted"], deny];
    } else if ([key isEqual:@"contacts"]) {
        if (request.choosingContacts) {
            title = @"How do you want to share contacts?";
            reason = @"Selecting contacts lets you pick the ones you want to add right now. "
                      @"You can always add more later. Allowing full access will add all of your contacts.";
            buttons = @[@[@"Select Contacts", @"limited", @"limited"],
                        @[@"Share All Contacts", @"allow", @"granted"]];
        } else {
            staged = YES;
            buttons = @[deny, @[@"Continue", @"learn-more", @""]];
        }
    } else if ([key isEqual:@"calendar"]) {
        staged = !add;
        buttons = add ? @[deny, @[@"Allow", @"allow", @"limited"]]
                      : @[@[@"Allow Full Access", @"allow", @"granted"], deny];
    } else if ([key isEqual:@"tracking"]) {
        buttons = @[@[@"Ask App Not to Track", @"deny", @"denied"], allow];
    } else if ([key isEqual:@"notifications"]) {
        title = [NSString stringWithFormat:@"“%@” Would Like to Send You Notifications", name];
    } else if ([key isEqual:@"location"]) {
        if ([request.kind isEqual:@"upgrade"]) {
            action = @"also use your location even when you are not using the app";
            buttons = @[@[@"Keep Only While Using", @"", @"granted"],
                        @[@"Change to Always Allow", @"", @"always"]];
        } else {
            action = @"use your location";
            buttons = @[@[@"Allow Once", @"", @"once"],
                        @[@"Allow While Using App", @"", request.kind ? @"always" : @"granted"],
                        @[@"Don’t Allow", @"", @"denied"]];
        }
    }
    if (!title) title = [NSString stringWithFormat:@"Allow “%@” to %@?", name, action];
    NSMutableDictionary *text = [@{@"title": title, @"text": reason, @"buttons": buttons} mutableCopy];
    if (service) text[@"id"] = service.firstObject;
    if (staged) text[@"staged"] = @YES;
    return appsim_prompt_localize(text, key, name);
}

static UIColor *tone(CGFloat light, CGFloat dark) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        CGFloat white = traits.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
        return [UIColor colorWithWhite:white alpha:1];
    }];
}

static UIView *glyph(NSString *name, UIColor *background, CGFloat side, CGFloat radius, CGFloat size) {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:size
        weight:UIImageSymbolWeightMedium];
    UIImage *image = [UIImage systemImageNamed:name withConfiguration:config]
        ?: [UIImage systemImageNamed:@"lock.fill" withConfiguration:config];
    UIImageView *view = [[UIImageView alloc] initWithImage:image];
    view.frame = CGRectMake(0, 0, side, side);
    view.backgroundColor = background;
    view.tintColor = UIColor.whiteColor;
    view.contentMode = UIViewContentModeCenter;
    view.clipsToBounds = YES;
    view.layer.cornerRadius = radius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    return view;
}

static UIView *promptIcon(NSString *key) {
    // Use UIKit symbols only. The app process never queries installed apps.
    NSDictionary *symbols = @{
        @"camera": @"camera.fill", @"microphone": @"microphone.fill",
        @"photos": @"photo.fill", @"photos-add": @"photo.fill",
        @"contacts": @"person.crop.circle.fill", @"calendar": @"calendar",
        @"reminders": @"list.bullet", @"motion": @"figure.walk.motion",
        @"speech": @"waveform", @"tracking": @"point.topleft.down.to.point.bottomright.curvepath.fill"
    };
    NSString *symbol = symbols[key];
    if (!symbol) return nil;
    UIColor *background = UIColor.systemOrangeColor;
    if ([key isEqual:@"camera"] || [key isEqual:@"speech"]) background = UIColor.systemGrayColor;
    if ([key isEqual:@"motion"]) background = UIColor.systemGreenColor;
    UIView *icon = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 69, 69)];
    [icon addSubview:glyph(symbol, background, 64, 15, 34)];
    UIView *badge = glyph(@"hand.raised.fill", UIColor.systemBlueColor, 29, 8, 16);
    badge.center = CGPointMake(54.5, 54.5);
    [icon addSubview:badge];
    return icon;
}

@interface AppSimAskBox : UIAccessibilityElement
@property(nonatomic, weak) UIView *card;
@end
@implementation AppSimAskBox
- (CGRect)accessibilityFrame {
    UIView *card = self.card;
    return card ? UIAccessibilityConvertFrameToScreenCoordinates(card.bounds, card) : CGRectZero;
}
@end

static void respond(AppSimAsk *request, NSString *choice);

@interface AppSimAskController : UIViewController
@property(nonatomic, strong) AppSimAsk *request;
@end

@implementation AppSimAskController {
    UIView *_card, *_icon;
    UIScrollView *_message;
    UILabel *_headline, *_body;
    NSMutableArray<UIButton *> *_buttons;
}

- (void)loadView {
    NSDictionary *copy = promptText(self.request);
    NSString *service = copy[@"id"] ? [@"kTCCService" stringByAppendingString:copy[@"id"]] : nil;
    self.view = [UIView new];
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.2];
    _card = [UIView new];
    _card.backgroundColor = tone(0.925, 0.17);
    _card.layer.cornerRadius = 34;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.layer.shadowOpacity = 0.18;
    _card.layer.shadowRadius = 24;
    _card.layer.shadowOffset = CGSizeMake(0, 8);
    [self.view addSubview:_card];
    _message = [UIScrollView new];
    [_card addSubview:_message];
    if (!self.request.choosingContacts) _icon = promptIcon(self.request.key);
    if (_icon) [_message addSubview:_icon];
    _headline = [UILabel new];
    _headline.text = copy[@"title"];
    _headline.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    _headline.textColor = UIColor.labelColor;
    _body = [UILabel new];
    _body.text = copy[@"text"];
    _body.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _body.textColor = UIColor.secondaryLabelColor;
    for (UILabel *label in @[_headline, _body]) {
        label.numberOfLines = 0;
        [_message addSubview:label];
    }

    _buttons = [NSMutableArray array];
    __weak AppSimAskController *weakSelf = self;
    for (NSArray<NSString *> *row in copy[@"buttons"]) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        [button setTitle:row[0] forState:UIControlStateNormal];
        [button setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
        [button setTitleColor:UIColor.secondaryLabelColor forState:UIControlStateHighlighted];
        button.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.backgroundColor = tone(0.795, 0.29);
        button.layer.cornerRadius = 24;
        if (service && row[1].length) {
            button.accessibilityIdentifier = [NSString stringWithFormat:@"%@-%@-button", service, row[1]];
        }
        [button addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            AppSimAskController *current = weakSelf;
            if (current && promptWindow.rootViewController == current) respond(current.request, row[2]);
        }] forControlEvents:UIControlEventTouchUpInside];
        [_card addSubview:button];
        [_buttons addObject:button];
    }
    AppSimAskBox *box = [[AppSimAskBox alloc] initWithAccessibilityContainer:self.view];
    box.card = _card;
    box.accessibilityLabel = copy[@"title"];
    if (service) {
        NSString *suffix = [copy[@"staged"] boolValue] ? @"-staged-alert" : @"-alert";
        box.accessibilityIdentifier = [service stringByAppendingString:suffix];
    }
    self.view.accessibilityElements = [@[box, _headline, _body] arrayByAddingObjectsFromArray:_buttons];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGSize size = self.view.bounds.size;
    CGFloat room = size.height - insets.top - insets.bottom - 24;
    CGFloat y = 22;
    if (_icon) {
        _icon.frame = CGRectMake(26, 20, 69, 69);
        y = 111;
    }
    for (UILabel *label in @[_headline, _body]) {
        CGFloat height = ceil([label sizeThatFits:CGSizeMake(260, 10000)].height);
        label.frame = CGRectMake(30, y, 260, height);
        y += height + (label == _headline ? 7.5 : 4);
    }
    BOOL pair = _buttons.count == 2;
    for (UIButton *button in _buttons) {
        if ([button.titleLabel sizeThatFits:CGSizeMake(1000, 48)].width > 124) pair = NO;
    }
    NSUInteger rows = pair ? 1 : _buttons.count;
    CGFloat footer = 16 + rows * 48 + (rows - 1) * 8 + 16;
    CGFloat top = MAX(0, MIN(y, room - footer));
    _message.contentSize = CGSizeMake(320, y);
    _message.frame = CGRectMake(0, 0, 320, top);
    for (NSUInteger i = 0; i < _buttons.count; i++) {
        _buttons[i].frame = pair ? CGRectMake(16 + i * 148, top + 16, 140, 48)
                                 : CGRectMake(16, top + 16 + i * 56, 288, 48);
    }
    CGFloat height = top + footer;
    _card.frame = CGRectMake(round((size.width - 320) / 2),
        insets.top + (size.height - insets.top - insets.bottom - height) / 2, 320, height);
    _card.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_card.bounds cornerRadius:34].CGPath;
}
@end

static UIWindowScene *appScene(void) {
    UIWindowScene *result = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)scene).windows.count)
            result = (UIWindowScene *)scene;
    }
    return result;
}

// Chain with the lifecycle adapter regardless of which installs first.
static void observeState(Class cls, SEL selector, NSInteger active, NSInteger paused) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != 2) return;
    NSInteger (*original)(id, SEL) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^NSInteger(id object) {
        NSInteger state = original(object, selector);
        return atomic_load(&inactive) && state == active ? paused : state;
    }));
}

static void setInactive(BOOL value) {
    if (atomic_exchange(&inactive, value) == value) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    UIApplication *application = UIApplication.sharedApplication;
    UIWindowScene *scene = appScene();
    id<UISceneDelegate> delegate = scene.delegate;
    if (value && [delegate respondsToSelector:@selector(sceneWillResignActive:)])
        [delegate sceneWillResignActive:scene];
    if (!value && [delegate respondsToSelector:@selector(sceneDidBecomeActive:)])
        [delegate sceneDidBecomeActive:scene];
    [center postNotificationName:value ? UISceneWillDeactivateNotification : UISceneDidActivateNotification
                         object:scene];
    id<UIApplicationDelegate> legacy = delegate ? nil : application.delegate;
    if (value && [legacy respondsToSelector:@selector(applicationWillResignActive:)])
        [legacy applicationWillResignActive:application];
    if (!value && [legacy respondsToSelector:@selector(applicationDidBecomeActive:)])
        [legacy applicationDidBecomeActive:application];
    [center postNotificationName:value ? UIApplicationWillResignActiveNotification :
                                         UIApplicationDidBecomeActiveNotification object:application];
}

static void presentNext(void) {
    AppSimAsk *request = pending.firstObject;
    if (!request) {
        promptWindow.hidden = YES;
        promptWindow = nil;
        setInactive(NO);
        return;
    }
    UIWindowScene *scene = appScene();
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (!promptWindow && pending.firstObject == request) presentNext();
        });
        return;
    }
    AppSimAskController *controller = [AppSimAskController new];
    controller.request = request;
    setInactive(YES);
    promptWindow.hidden = YES;
    promptWindow = [[UIWindow alloc] initWithWindowScene:scene];
    promptWindow.windowLevel = UIWindowLevelAlert + 1000;
    promptWindow.rootViewController = controller;
    promptWindow.hidden = NO;
}

static void respond(AppSimAsk *request, NSString *choice) {
    BOOL first = pending.firstObject == request;
    if (first && !choice.length) {
        request.choosingContacts = YES;
        presentNext();
        return;
    }
    [pending removeObjectIdenticalTo:request];
    for (PromptAnswer answer in request.answers) answer(choice);
    if (first) presentNext();
}

void ask_show(NSString *key, NSString *kind, PromptAnswer answer) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pending = [NSMutableArray array];
        observeState(UIApplication.class, @selector(applicationState),
                     UIApplicationStateActive, UIApplicationStateInactive);
        observeState(UIScene.class, @selector(activationState),
                     UISceneActivationStateForegroundActive, UISceneActivationStateForegroundInactive);
    });
    for (AppSimAsk *request in pending) {
        if ([request.key isEqual:key]) {
            [request.answers addObject:[answer copy]];
            return;
        }
    }
    AppSimAsk *request = [AppSimAsk new];
    request.key = key;
    request.kind = kind;
    request.answers = [NSMutableArray arrayWithObject:[answer copy]];
    [pending addObject:request];
    if (pending.count == 1) presentNext();
}

void ask_answer(NSString *key, NSString *choice) {
    for (AppSimAsk *request in pending.copy) {
        if ([key isEqual:@"*"] || [request.key isEqual:key]) respond(request, choice);
    }
}

NSArray *ask_waiting(void) {
    return [pending valueForKey:@"key"] ?: @[];
}
