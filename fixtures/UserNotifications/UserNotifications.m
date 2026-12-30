// A local order update. This app never requests permission, registers for
// push or schedules a notification. Only a substituted center is accepted.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>

@interface OrderApp : UIResponder <UIApplicationDelegate, UNUserNotificationCenterDelegate>
@property(nonatomic, strong) UNUserNotificationCenter *inbox;
@property(nonatomic, strong) UNNotificationRequest *lastRequest;
@property(nonatomic, strong) UILabel *counts;
@property(nonatomic, strong) UILabel *detail;
@property(nonatomic, strong) UILabel *finished;
@property(nonatomic, copy) void (^pending)(void);
@property(nonatomic) NSUInteger received;
@property(nonatomic) NSUInteger opened;
@end

@implementation OrderApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    Method factory = class_getClassMethod(UNUserNotificationCenter.class, @selector(currentNotificationCenter));
    if (factory && imp_getBlock(method_getImplementation(factory))) {
        self.inbox = UNUserNotificationCenter.currentNotificationCenter;
        self.inbox.delegate = self;
    }
    return YES;
}

- (void)show:(NSString *)action content:(UNNotificationContent *)content {
    self.counts.text = [NSString stringWithFormat:@"%lu / %lu",
                        (unsigned long)self.received, (unsigned long)self.opened];
    self.detail.text = [NSString stringWithFormat:@"%@ %@ %@ %@", action, content.title,
                        content.body, content.userInfo[@"route"]];
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completion {
    UNNotificationRequest *request = notification.request;
    UNNotificationContent *content = request.content;
    if (center != self.inbox || ![notification isKindOfClass:UNNotification.class]
        || !notification.date || !request.identifier.length || request.trigger || content.badge
        || content.sound || content.userInfo[@"aps"] || ![content.userInfo[@"route"] isKindOfClass:NSString.class]) {
        self.detail.text = @"Unexpected delivery";
        completion(UNNotificationPresentationOptionNone);
        return;
    }
    self.lastRequest = request;
    self.received++;
    [self show:@"Received" content:content];
    NSString *mode = content.userInfo[@"mode"];
    if ([mode isEqual:@"hold"]) {
        self.pending = ^{
            completion(UNNotificationPresentationOptionList);
            completion(UNNotificationPresentationOptionNone);
        };
    } else if ([mode isEqual:@"suppress"]) {
        completion(UNNotificationPresentationOptionNone);
        completion(UNNotificationPresentationOptionBanner);
    } else if ([mode isEqual:@"throw"]) {
        @throw [NSException exceptionWithName:@"FixtureError" reason:@"Delegate failed" userInfo:nil];
    } else {
        completion(UNNotificationPresentationOptionBanner);
        completion(UNNotificationPresentationOptionNone);
    }
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completion {
    UNNotificationRequest *request = response.notification.request;
    if (center != self.inbox || ![response isKindOfClass:UNNotificationResponse.class]
        || ![response.actionIdentifier isEqual:UNNotificationDefaultActionIdentifier]
        || ![request.identifier isEqual:self.lastRequest.identifier]
        || ![request.content.userInfo isEqual:self.lastRequest.content.userInfo]
        || ![request.content.title isEqual:self.lastRequest.content.title]
        || ![request.content.body isEqual:self.lastRequest.content.body]) {
        self.detail.text = @"Unexpected tap";
        completion();
        return;
    }
    self.opened++;
    [self show:@"Opened" content:request.content];
    self.lastRequest = nil;
    if ([request.content.userInfo[@"mode"] isEqual:@"hold-tap"]) self.pending = completion;
    else completion();
}

- (void)finishPending {
    void (^reply)(void) = self.pending;
    self.pending = nil;
    if (reply) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        reply();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.finished.text = @(self.finished.text.integerValue + 1).stringValue;
        });
    });
}

- (void)clearInbox {
    [self.inbox removeAllDeliveredNotifications];
}

- (void)detach {
    self.inbox.delegate = nil;
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *screen = [UIViewController new];
    screen.view.backgroundColor = UIColor.systemBackgroundColor;
    OrderApp *app = (OrderApp *)UIApplication.sharedApplication.delegate;
    app.counts = [[UILabel alloc] initWithFrame:CGRectMake(20, 100, 300, 40)];
    app.counts.accessibilityIdentifier = @"counts";
    app.counts.text = @"0 / 0";
    [screen.view addSubview:app.counts];
    app.detail = [[UILabel alloc] initWithFrame:CGRectMake(20, 145, 300, 90)];
    app.detail.accessibilityIdentifier = @"detail";
    app.detail.numberOfLines = 0;
    app.detail.text = app.inbox ? @"Ready" : @"Unavailable";
    [screen.view addSubview:app.detail];
    app.finished = [[UILabel alloc] initWithFrame:CGRectMake(20, 430, 300, 40)];
    app.finished.accessibilityIdentifier = @"finished";
    app.finished.text = @"0";
    [screen.view addSubview:app.finished];
    NSArray *labels = @[@"Finish callback", @"Clear inbox", @"Disconnect"];
    NSArray *identifiers = @[@"finish", @"clear", @"detach"];
    SEL actions[] = {@selector(finishPending), @selector(clearInbox), @selector(detach)};
    for (NSUInteger i = 0; i < labels.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(20, 250 + i * 60, 270, 48);
        button.accessibilityIdentifier = identifiers[i];
        [button setTitle:labels[i] forState:UIControlStateNormal];
        [button addTarget:app action:actions[i] forControlEvents:UIControlEventTouchUpInside];
        [screen.view addSubview:button];
    }
    self.window.rootViewController = screen;
    [self.window makeKeyAndVisible];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(OrderApp.class));
    }
}
