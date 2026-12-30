#import "lifecycle.h"
#import "home.h"
#import "window_access.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <os/lock.h>
#include <time.h>
#include <stdatomic.h>
#include <string.h>

extern NSArray *ask_waiting(void);

// The process and its windows stay live. Only calls made from the app and
// its bundled frameworks see the simulated state during a transition.
typedef NS_ENUM(int, Phase) { Passthrough, Inactive, Background, Active };
static _Atomic(Phase) phase;
static __weak UIWindowScene *targetScene;
static __weak UIApplication *targetApplication;
static IMP originalAppState;
static IMP originalSceneState;
static BOOL transitioning;

BOOL appsim_background(void) {
    return atomic_load(&phase) == Background;
}

static BOOL appCaller(void *address) {
    Dl_info info;
    return dladdr(address, &info) && info.dli_fname && strstr(info.dli_fname, "/app.app/");
}

static UIApplicationState applicationState(UIApplication *app, SEL selector) {
    Phase current = atomic_load(&phase);
    if (current != Passthrough && app == targetApplication && appCaller(__builtin_return_address(0))) {
        if (current == Background) return UIApplicationStateBackground;
        if (current == Inactive) return UIApplicationStateInactive;
        return UIApplicationStateActive;
    }
    return ((UIApplicationState (*)(id, SEL))originalAppState)(app, selector);
}

static UISceneActivationState sceneState(UIScene *scene, SEL selector) {
    Phase current = atomic_load(&phase);
    if (current != Passthrough && scene == targetScene && appCaller(__builtin_return_address(0))) {
        if (current == Background) return UISceneActivationStateBackground;
        if (current == Inactive) return UISceneActivationStateForegroundInactive;
        return UISceneActivationStateForegroundActive;
    }
    return ((UISceneActivationState (*)(id, SEL))originalSceneState)(scene, selector);
}

static BOOL validGetter(Method method) {
    if (!method || method_getNumberOfArguments(method) != 2) return NO;
    char encoding[32] = {0};
    method_getReturnType(method, encoding, sizeof(encoding));
    return strcmp(encoding, @encode(NSInteger)) == 0;
}

// Install lazily, after launch and only for a requested transition. Chain
// through existing implementations so startup and permission prompts retain
// their normal behavior outside an explicit background interval.
static BOOL prepare(UIApplication *app, UIWindowScene *scene) {
    Method am = class_getInstanceMethod(object_getClass(app), @selector(applicationState));
    Method sm = scene ? class_getInstanceMethod(object_getClass(scene), @selector(activationState)) : NULL;
    if (!validGetter(am) || (scene && !validGetter(sm))) return NO;
    if (!originalAppState) {
        originalAppState = method_getImplementation(am);
        method_setImplementation(am, (IMP)applicationState);
    }
    if (scene && !originalSceneState) {
        originalSceneState = method_getImplementation(sm);
        method_setImplementation(sm, (IMP)sceneState);
    }
    targetApplication = app;
    targetScene = scene;
    return YES;
}

static NSString *hostApplicationState(UIApplication *application) {
    switch (application.applicationState) {
        case UIApplicationStateActive: return @"active";
        case UIApplicationStateInactive: return @"inactive";
        case UIApplicationStateBackground: return @"background";
    }
    return @"unknown";
}

static NSString *hostSceneState(UIWindowScene *scene) {
    if (!scene) return @"unattached";
    switch (scene.activationState) {
        case UISceneActivationStateForegroundActive: return @"active";
        case UISceneActivationStateForegroundInactive: return @"inactive";
        case UISceneActivationStateBackground: return @"background";
        case UISceneActivationStateUnattached: return @"unattached";
    }
    return @"unknown";
}

// Scene-based apps receive scene delegate callbacks. Legacy apps receive
// application delegate callbacks. Both observe the application notifications.
static void notify(UIApplication *app, UIWindowScene *scene, SEL sceneCallback, SEL appCallback,
                   NSNotificationName sceneEvent, NSNotificationName appEvent) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    id sceneDelegate = scene.delegate;
    id delegate = sceneDelegate ?: app.delegate;
    SEL callback = sceneDelegate ? sceneCallback : appCallback;
    if ([delegate respondsToSelector:callback]) {
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, callback, sceneDelegate ? (id)scene : app);
    }
    if (scene) [center postNotificationName:sceneEvent object:scene];
    [center postNotificationName:appEvent object:app];
}

// A single simulated fetch belongs to this app process. UIKit delegates can
// complete synchronously, on another queue, twice or after the next fetch.
// Retain only the ordinal, a deadline and the first completion result.
typedef enum { FetchIdle, FetchPending, FetchNew, FetchEmpty, FetchFailed,
               FetchExpired, FetchInvalid, FetchException } FetchResult;
static os_unfair_lock fetchLock = OS_UNFAIR_LOCK_INIT;
static uint64_t delivered, due;
static FetchResult fetch;

static void expireFetch(void) {
    if (fetch == FetchPending && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= due)
        fetch = FetchExpired;
}

static void finishFetch(uint64_t ordinal, FetchResult outcome) {
    os_unfair_lock_lock(&fetchLock);
    expireFetch();
    if (ordinal == delivered && fetch == FetchPending) fetch = outcome;
    os_unfair_lock_unlock(&fetchLock);
}

static NSDictionary *notification(UIApplication *app, NSDictionary *request, BOOL background) {
    id<UIApplicationDelegate> delegate = app.delegate;
    SEL callback = @selector(application:didReceiveRemoteNotification:fetchCompletionHandler:);
    BOOL available = [delegate respondsToSelector:callback];
    if ([request[@"cmd"] isEqual:@"notification_status"]) {
        os_unfair_lock_lock(&fetchLock);
        expireFetch();
        FetchResult state = fetch;
        uint64_t count = delivered;
        os_unfair_lock_unlock(&fetchLock);
        NSString *names[] = {@"idle", @"pending", @"new_data", @"no_data", @"failed",
                             @"expired", @"invalid_result", @"exception"};
        return @{@"available": @(available), @"deliveries": @(count), @"result": names[state]};
    }
    if (!available) return @{@"error": @"unsupported"};
    if (!background || ask_waiting().count) return @{@"error": @"conflict"};
    NSDictionary *data = request[@"data"];
    if (![data isKindOfClass:NSDictionary.class] || data.count > 64 || data[@"aps"])
        return @{@"error": @"invalid_request"};
    for (NSString *key in data) {
        if (![key isKindOfClass:NSString.class] || !key.length ||
            ![data[key] isKindOfClass:NSString.class]) return @{@"error": @"invalid_request"};
    }
    NSMutableDictionary *payload = data.mutableCopy;
    payload[@"aps"] = @{@"content-available": @1};
    os_unfair_lock_lock(&fetchLock);
    expireFetch();
    if (fetch == FetchPending || delivered == UINT64_MAX) {
        os_unfair_lock_unlock(&fetchLock);
        return @{@"error": @"conflict"};
    }
    uint64_t ordinal = ++delivered;
    due = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 30 * NSEC_PER_SEC;
    fetch = FetchPending;
    os_unfair_lock_unlock(&fetchLock);
    @try {
        [delegate application:app didReceiveRemoteNotification:payload.copy
            fetchCompletionHandler:^(UIBackgroundFetchResult value) {
                FetchResult outcome = FetchInvalid;
                switch (value) {
                    case UIBackgroundFetchResultNewData: outcome = FetchNew; break;
                    case UIBackgroundFetchResultNoData: outcome = FetchEmpty; break;
                    case UIBackgroundFetchResultFailed: outcome = FetchFailed; break;
                }
                finishFetch(ordinal, outcome);
            }];
    } @catch (__unused NSException *exception) {
        finishFetch(ordinal, FetchException);
        return @{@"error": @"agent_exception"};
    }
    return @{@"dispatched": @YES};
}

NSDictionary *appsim_lifecycle(NSDictionary *request) {
    NSString *command = request[@"cmd"];
    BOOL read = [command isEqual:@"lifecycle"];
    BOOL notifyApp = [command isEqual:@"notification_status"] || [command isEqual:@"background_notification"];
    if (!read && !notifyApp && ![command isEqual:@"app_state"]) return nil;
    NSDictionary *unsupported = @{@"error": @"unsupported"};
    if (!NSThread.isMainThread || transitioning) return unsupported;
    UIApplication *application = UIApplication.sharedApplication;
    UIWindowScene *scene = nil;
    for (UIScene *candidate in application.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class] ||
            ![candidate.session.role isEqual:UIWindowSceneSessionRoleApplication]) continue;
        if (scene) return unsupported;
        scene = (UIWindowScene *)candidate;
    }
    BOOL background = atomic_load(&phase) == Background;
    if (notifyApp) return notification(application, request, background);
    if (read) {
        return @{@"state": background ? @"background" : @"foreground", @"simulated": @YES,
                 @"hostApplicationState": hostApplicationState(application),
                 @"hostSceneState": hostSceneState(scene), @"processSuspended": @NO};
    }
    id value = request[@"value"];
    BOOL requested = [value isEqual:@"background"];
    if (!requested && ![value isEqual:@"foreground"]) return @{@"error": @"invalid_request"};
    NSDictionary *receipt = @{@"dispatched": @YES};
    if (background == requested) return receipt;
    if (ask_waiting().count || !prepare(application, scene)) return unsupported;
    transitioning = YES;
    @try {
        atomic_store(&phase, Inactive);
        if (requested) {
            notify(application, scene, @selector(sceneWillResignActive:), @selector(applicationWillResignActive:),
                   UISceneWillDeactivateNotification, UIApplicationWillResignActiveNotification);
            atomic_store(&phase, Background);
            notify(application, scene, @selector(sceneDidEnterBackground:), @selector(applicationDidEnterBackground:),
                   UISceneDidEnterBackgroundNotification, UIApplicationDidEnterBackgroundNotification);
        } else {
            notify(application, scene, @selector(sceneWillEnterForeground:), @selector(applicationWillEnterForeground:),
                   UISceneWillEnterForegroundNotification, UIApplicationWillEnterForegroundNotification);
            atomic_store(&phase, Active);
            notify(application, scene, @selector(sceneDidBecomeActive:), @selector(applicationDidBecomeActive:),
                   UISceneDidActivateNotification, UIApplicationDidBecomeActiveNotification);
        }
    } @finally {
        atomic_store(&phase, requested ? Background : Passthrough);
        transitioning = NO;
        appsim_home_sync(windows().firstObject);
    }
    return receipt;
}
