#import "user_notifications.h"
#import "lifecycle.h"
#import "permission_requests.h"
#import "permission_store.h"
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#include <time.h>

// Keep framework types for Swift delegates. Their public initializers are
// unavailable, so the synthetic objects own their complete state locally.
@interface AppsimNotification : UNNotification
@property(copy) NSDate *timestamp;
@property(copy) UNNotificationRequest *localRequest;
@end
@implementation AppsimNotification
- (NSDate *)date { return _timestamp; }
- (UNNotificationRequest *)request { return _localRequest; }
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

@interface AppsimNotificationResponse : UNNotificationResponse
@property(strong) UNNotification *item;
@end
@implementation AppsimNotificationResponse
- (UNNotification *)notification { return _item; }
- (NSString *)actionIdentifier { return UNNotificationDefaultActionIdentifier; }
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

@interface AppsimNotificationSettings : UNNotificationSettings
@property UNAuthorizationStatus status;
@end
@implementation AppsimNotificationSettings
- (UNAuthorizationStatus)authorizationStatus { return _status; }
- (UNNotificationSetting)alertSetting {
    return _status == UNAuthorizationStatusAuthorized ? UNNotificationSettingEnabled : UNNotificationSettingDisabled;
}
- (UNNotificationSetting)notificationCenterSetting { return self.alertSetting; }
- (UNAlertStyle)alertStyle {
    return _status == UNAuthorizationStatusAuthorized ? UNAlertStyleBanner : UNAlertStyleNone;
}
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

@interface AppsimUserNotificationCenter : UNUserNotificationCenter
@property(weak) id<UNUserNotificationCenterDelegate> localDelegate;
@property(copy) NSSet<UNNotificationCategory *> *localCategories;
@end

// Each callback may finish on any queue. The ordinal and the exact pending
// phase protect both a later delivery and the tap on this same delivery.
typedef enum { Idle, Presenting, Presented, Suppressed, Responding, Responded,
               Expired, Exception, Revoked } NotificationState;
static const uint64_t maxDelivery = (1ULL << 53) - 1;
static AppsimUserNotificationCenter *center;
static NSObject *stateLock;
static dispatch_source_t expiryTimer;
static NotificationState state;
static uint64_t delivery, deadline;
static AppsimNotification *current;

static BOOL authorized(void) {
    return [appsim_permissions_current()[@"notifications"] isEqual:@"granted"];
}

static BOOL pending(void) {
    return state == Presenting || state == Responding;
}

// Called with stateLock held. Only a presentation in progress or a visible
// delivery may hold a payload for the next tap.
static void update(NotificationState next) {
    state = next;
    if (next != Presenting && next != Presented) current = nil;
    if (!pending()) dispatch_source_set_timer(expiryTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
}

static void revoked(void) {
    @synchronized (stateLock) {
        if (pending() || state == Presented) update(Revoked);
    }
}

static void expire(void) {
    if (pending() && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= deadline) update(Expired);
}

static void armExpiry(void) {
    // A dispatch timer may fire early. Recheck the active ordinal's
    // monotonic deadline before expiring it or arming the remaining delay.
    if (!pending()) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (now >= deadline) {
        update(Expired);
        return;
    }
    dispatch_source_set_timer(expiryTimer, dispatch_time(DISPATCH_TIME_NOW, deadline - now),
                              DISPATCH_TIME_FOREVER, 0);
}

static void finish(uint64_t ordinal, NotificationState expected, NotificationState result) {
    @synchronized (stateLock) {
        expire();
        if (ordinal == delivery && state == expected) update(authorized() ? result : Revoked);
    }
}

// Never create a host center. The permission adapters on the superclass
// already own authorization requests and the in-memory pending request APIs.
// Delivered items and categories here are process-local. No system badge is set.
@implementation AppsimUserNotificationCenter
- (id<UNUserNotificationCenterDelegate>)delegate { return self.localDelegate; }
- (void)setDelegate:(id<UNUserNotificationCenterDelegate>)delegate { self.localDelegate = delegate; }
- (BOOL)supportsContentExtensions { return NO; }
- (void)setNotificationCategories:(NSSet<UNNotificationCategory *> *)categories {
    self.localCategories = categories;
}
- (void)getNotificationCategoriesWithCompletionHandler:(void (^)(NSSet<UNNotificationCategory *> *))reply {
    NSSet *categories = self.localCategories ?: [NSSet set];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ reply(categories); });
}
- (void)getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings *))reply {
    AppsimNotificationSettings *snapshot = class_createInstance(AppsimNotificationSettings.class, 0);
    NSString *choice = appsim_permissions_current()[@"notifications"];
    if ([choice isEqual:@"granted"]) snapshot.status = UNAuthorizationStatusAuthorized;
    else if ([choice isEqual:@"provisional"]) snapshot.status = UNAuthorizationStatusProvisional;
    else if ([choice isEqual:@"denied"]) snapshot.status = UNAuthorizationStatusDenied;
    else snapshot.status = UNAuthorizationStatusNotDetermined;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ reply(snapshot); });
}
- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray<UNNotification *> *))reply {
    NSArray *items;
    @synchronized (stateLock) {
        items = state == Presented && authorized() ? @[current] : @[];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ reply(items); });
}
- (void)removeDeliveredNotificationsWithIdentifiers:(NSArray<NSString *> *)identifiers {
    @synchronized (stateLock) {
        if (state == Presented && [identifiers containsObject:current.request.identifier]) update(Suppressed);
    }
}
- (void)removeAllDeliveredNotifications {
    @synchronized (stateLock) {
        if (state == Presented) update(Suppressed);
    }
}
- (void)setBadgeCount:(NSInteger)count withCompletionHandler:(void (^)(NSError *))reply {
    if (reply) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        reply([NSError errorWithDomain:UNErrorDomain code:UNErrorCodeNotificationsNotAllowed userInfo:nil]);
    });
}
@end

BOOL appsim_user_notifications_install(void) {
    if (center) return YES;
    Method method = class_getClassMethod(UNUserNotificationCenter.class, @selector(currentNotificationCenter));
    if (!method || method_getNumberOfArguments(method) != 2) return NO;
    char type[32] = {0};
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != '@') return NO;
    stateLock = [NSObject new];
    expiryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
    if (!expiryTimer) return NO;
    dispatch_source_set_event_handler(expiryTimer, ^{
        @synchronized (stateLock) { armExpiry(); }
    });
    dispatch_resume(expiryTimer);
    center = class_createInstance(AppsimUserNotificationCenter.class, 0);
    if (!center) return NO;
    appsim_notifications_on_revoke(revoked);
    IMP factory = imp_implementationWithBlock(^UNUserNotificationCenter *(__unused id receiver) {
        return center;
    });
    if (!factory) return NO;
    method_setImplementation(method, factory);
    return YES;
}

static BOOL text(id value, NSUInteger limit) {
    return [value isKindOfClass:NSString.class] && [value canBeConvertedToEncoding:NSUTF8StringEncoding]
        && [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= limit
        && [value rangeOfString:@"\0"].location == NSNotFound;
}

static AppsimNotification *makeNotification(NSDictionary *request) {
    NSString *title = request[@"title"], *body = request[@"body"];
    NSDictionary *data = request[@"data"];
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    if (!text(title, 128) || !text(body, 1024) ||
        (![title stringByTrimmingCharactersInSet:space].length && ![body stringByTrimmingCharactersInSet:space].length)
        || ![data isKindOfClass:NSDictionary.class] || data.count > 64 || data[@"aps"]) return nil;
    NSUInteger bytes = [title lengthOfBytesUsingEncoding:NSUTF8StringEncoding]
        + [body lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    for (NSString *key in data) {
        if (!text(key, 128) || !key.length || !text(data[key], 4096)
            || [key rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
        bytes += [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding]
            + [data[key] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (bytes > 4096) return nil;
    }
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = title;
    content.body = body;
    content.userInfo = [data copy];
    AppsimNotification *item = class_createInstance(AppsimNotification.class, 0);
    item.timestamp = [NSDate date];
    item.localRequest = [UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString
                                                           content:content trigger:nil];
    return item;
}

NSDictionary *appsim_user_notifications_command(NSDictionary *request) {
    NSString *command = request[@"cmd"];
    BOOL read = [command isEqual:@"user_notifications"];
    BOOL present = [command isEqual:@"deliver_notification"];
    if (!read && !present && ![command isEqual:@"respond_notification"]) return nil;
    NSDictionary *unsupported = @{@"error": @"unsupported"};
    NSDictionary *conflict = @{@"error": @"conflict"};
    if (!center || !NSThread.isMainThread) return unsupported;
    id<UNUserNotificationCenterDelegate> delegate = center.delegate;
    BOOL canPresent = [delegate respondsToSelector:
        @selector(userNotificationCenter:willPresentNotification:withCompletionHandler:)];
    BOOL canRespond = [delegate respondsToSelector:
        @selector(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)];
    if (read) {
        NSString *names[] = {@"idle", @"presenting", @"presented", @"suppressed", @"responding",
                             @"responded", @"expired", @"exception", @"revoked"};
        @synchronized (stateLock) {
            expire();
            BOOL allowed = authorized();
            if (!allowed && (pending() || state == Presented)) update(Revoked);
            return @{@"authorized": @(allowed), @"can_present": @(canPresent), @"can_respond": @(canRespond),
                     @"delivery": @(delivery), @"state": names[state]};
        }
    }
    if (present ? !canPresent : !canRespond) return unsupported;
    NSDictionary *lifecycle = appsim_lifecycle(@{@"cmd": @"lifecycle"});
    if (lifecycle[@"error"]) return unsupported;
    if (![lifecycle[@"state"] isEqual:@"foreground"] || appsim_pending_permissions().count || !authorized())
        return conflict;

    AppsimNotification *item = present ? makeNotification(request) : nil;
    NSNumber *selected = request[@"delivery"];
    if ((present && !item) || (!present && (![selected isKindOfClass:NSNumber.class]
        || CFGetTypeID((__bridge CFTypeRef)selected) == CFBooleanGetTypeID()
        || CFNumberIsFloatType((__bridge CFNumberRef)selected)
        || selected.longLongValue <= 0 || selected.unsignedLongLongValue > maxDelivery)))
        return @{@"error": @"invalid_request"};

    uint64_t ordinal;
    NotificationState expected = present ? Presenting : Responding;
    @synchronized (stateLock) {
        expire();
        if (pending() || !authorized()) return conflict;
        if (present) {
            if (delivery == maxDelivery) return conflict;
            ++delivery;
            current = item;
        } else {
            if (state != Presented || selected.unsignedLongLongValue != delivery) return conflict;
            item = current;
        }
        ordinal = delivery;
        deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 30 * NSEC_PER_SEC;
        update(expected);
        // One generation-local timer releases stalled presentations even
        // when a client stops polling. Old events recheck the active deadline.
        armExpiry();
    }
    @try {
        if (present) {
            [delegate userNotificationCenter:center willPresentNotification:item
                withCompletionHandler:^(UNNotificationPresentationOptions options) {
                    UNNotificationPresentationOptions visible = UNNotificationPresentationOptionList
                        | UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionAlert;
                    finish(ordinal, Presenting, (options & visible) ? Presented : Suppressed);
                }];
        } else {
            AppsimNotificationResponse *response = class_createInstance(AppsimNotificationResponse.class, 0);
            response.item = item;
            [delegate userNotificationCenter:center didReceiveNotificationResponse:response
                withCompletionHandler:^{ finish(ordinal, Responding, Responded); }];
        }
    } @catch (__unused NSException *exception) {
        finish(ordinal, expected, Exception);
        return @{@"error": @"agent_exception"};
    }
    return @{@"dispatched": @YES};
}
