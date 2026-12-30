// Request permission only through the installed simulation blocks. Never
// start capture, read contacts, fetch photos, create events or use the GPS.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AppTrackingTransparency/AppTrackingTransparency.h>
#import <Contacts/Contacts.h>
#import <CoreLocation/CoreLocation.h>
#import <CoreMotion/CoreMotion.h>
#import <EventKit/EventKit.h>
#import <Photos/Photos.h>
#import <Speech/Speech.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>

static BOOL simulated(Method method) {
    return NSClassFromString(@"AppSimAsk") && method && imp_getBlock(method_getImplementation(method));
}

@interface PromptScreen : UIViewController
@property(nonatomic, strong) UILabel *result;
@property(nonatomic, strong) CLLocationManager *location;
@end

@implementation PromptScreen
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.result = [[UILabel alloc] initWithFrame:CGRectMake(24, 84, 340, 48)];
    self.result.text = @"Ready";
    self.result.accessibilityIdentifier = @"result";
    [self.view addSubview:self.result];
    UILabel *locale = [[UILabel alloc] initWithFrame:CGRectMake(24, 130, 340, 32)];
    locale.accessibilityIdentifier = @"locale";
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    locale.text = [NSString stringWithFormat:@"%@ %@ %@ %@",
        [defaults stringArrayForKey:@"AppleLanguages"].firstObject, [defaults stringForKey:@"AppleLocale"],
        NSLocale.preferredLanguages.firstObject, NSLocale.currentLocale.localeIdentifier];
    [self.view addSubview:locale];
    NSArray *requests = @[@"camera", @"microphone", @"photos", @"photos-add", @"contacts",
                          @"notifications", @"calendar", @"calendar-add", @"reminders",
                          @"location", @"location-always", @"tracking", @"speech", @"motion"];
    for (NSUInteger index = 0; index < requests.count; ++index) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.accessibilityIdentifier = requests[index];
        [button setTitle:requests[index] forState:UIControlStateNormal];
        button.frame = CGRectMake(16 + (index % 2) * 178, 174 + (index / 2) * 60, 176, 52);
        [button addTarget:self action:@selector(request:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
    }
}

- (void)request:(UIButton *)button {
    NSString *key = button.accessibilityIdentifier;
    self.result.text = @"Unavailable";
    void (^answer)(BOOL, NSError *) = ^(BOOL granted, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.result.text = [key stringByAppendingString:granted ? @" granted" : @" denied"];
        });
    };
    if ([key isEqual:@"camera"] || [key isEqual:@"microphone"]) {
        if (!simulated(class_getClassMethod(AVCaptureDevice.class,
                                        @selector(requestAccessForMediaType:completionHandler:)))) return;
        AVMediaType type = [key isEqual:@"camera"] ? AVMediaTypeVideo : AVMediaTypeAudio;
        [AVCaptureDevice requestAccessForMediaType:type completionHandler:^(BOOL ok) { answer(ok, nil); }];
    } else if ([key isEqual:@"photos"] || [key isEqual:@"photos-add"]) {
        if (!simulated(class_getClassMethod(PHPhotoLibrary.class,
                                        @selector(requestAuthorizationForAccessLevel:handler:)))) return;
        PHAccessLevel level = [key isEqual:@"photos"] ? PHAccessLevelReadWrite : PHAccessLevelAddOnly;
        [PHPhotoLibrary requestAuthorizationForAccessLevel:level handler:^(PHAuthorizationStatus status) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.result.text = status == PHAuthorizationStatusLimited ? @"photos limited" :
                    status == PHAuthorizationStatusAuthorized ? @"photos granted" : @"photos denied";
            });
        }];
    } else if ([key isEqual:@"contacts"]) {
        if (!simulated(class_getInstanceMethod(CNContactStore.class,
                                       @selector(requestAccessForEntityType:completionHandler:)))) return;
        [[CNContactStore new] requestAccessForEntityType:CNEntityTypeContacts completionHandler:answer];
    } else if ([key isEqual:@"notifications"]) {
        if (!simulated(class_getInstanceMethod(UNUserNotificationCenter.class,
                                    @selector(requestAuthorizationWithOptions:completionHandler:)))) return;
        [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert
                                                                         completionHandler:answer];
    } else if ([key isEqual:@"location"] || [key isEqual:@"location-always"]) {
        BOOL always = [key isEqual:@"location-always"];
        SEL request = always ? @selector(requestAlwaysAuthorization) : @selector(requestWhenInUseAuthorization);
        if (!simulated(class_getInstanceMethod(CLLocationManager.class, request))) return;
        if (!self.location) self.location = [CLLocationManager new];
        if (always) [self.location requestAlwaysAuthorization];
        else [self.location requestWhenInUseAuthorization];
    } else if ([key isEqual:@"reminders"]) {
        if (!simulated(class_getInstanceMethod(EKEventStore.class,
                                             @selector(requestFullAccessToRemindersWithCompletion:)))) return;
        [[EKEventStore new] requestFullAccessToRemindersWithCompletion:answer];
    } else if ([key isEqual:@"calendar-add"]) {
        if (!simulated(class_getInstanceMethod(EKEventStore.class,
                                             @selector(requestWriteOnlyAccessToEventsWithCompletion:)))) return;
        [[EKEventStore new] requestWriteOnlyAccessToEventsWithCompletion:answer];
    } else if ([key isEqual:@"calendar"]) {
        if (!simulated(class_getInstanceMethod(EKEventStore.class,
                                             @selector(requestFullAccessToEventsWithCompletion:)))) return;
        [[EKEventStore new] requestFullAccessToEventsWithCompletion:answer];
    } else if ([key isEqual:@"tracking"]) {
        if (!simulated(class_getClassMethod(ATTrackingManager.class,
                                           @selector(requestTrackingAuthorizationWithCompletionHandler:)))) return;
        [ATTrackingManager requestTrackingAuthorizationWithCompletionHandler:^(ATTrackingManagerAuthorizationStatus status) {
            answer(status == ATTrackingManagerAuthorizationStatusAuthorized, nil);
        }];
    } else if ([key isEqual:@"speech"]) {
        if (!simulated(class_getClassMethod(SFSpeechRecognizer.class, @selector(requestAuthorization:)))) return;
        [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus status) {
            answer(status == SFSpeechRecognizerAuthorizationStatusAuthorized, nil);
        }];
    } else if ([key isEqual:@"motion"]) {
        // The simulation presents this sheet on a query. Use an empty interval.
        if (!simulated(class_getInstanceMethod(CMMotionActivityManager.class,
                                       @selector(queryActivityStartingFromDate:toDate:toQueue:withHandler:)))) return;
        NSDate *instant = NSDate.distantPast;
        [[CMMotionActivityManager new] queryActivityStartingFromDate:instant toDate:instant
            toQueue:NSOperationQueue.mainQueue withHandler:^(NSArray<CMMotionActivity *> *activities, NSError *error) {
                answer(error == nil && activities.count == 0, error);
            }];
    }
}
@end

@interface PromptScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation PromptScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [PromptScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface PromptApp : UIResponder <UIApplicationDelegate>
@end
@implementation PromptApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(PromptApp.class));
    }
}
