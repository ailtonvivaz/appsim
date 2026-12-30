// Permission selector list adapted from simless Runtime/Permissions.swift
// (Apache-2.0, Copyright 2026 Abacus.AI, Inc.). See NOTICE.
#import "permission_hooks.h"
#import "phone_fidelity.h"
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

typedef void (^GrantHandler)(BOOL granted);
typedef void (^AccessHandler)(BOOL granted, NSError *error);
typedef void (^StatusHandler)(NSInteger status);
typedef void (^ContactVisitor)(id contact, BOOL *stop);
typedef NSError *__autoreleasing *ErrorOutput;

// Check the ABI of each method independently of frame offsets and SDK
// spellings. Some runtimes omit block annotations or use signed enum storage.
static BOOL compatible(const char *type, const char *expected) {
    type += strspn(type, "rnNoORV");
    if (!strcmp(type, expected)) return YES;
    if (!strcmp(expected, @encode(id))) return type[0] == '@' && type[1] == '"';
    if (!strcmp(expected, @encode(ErrorOutput)))
        return type[0] == '^' && compatible(type + 1, @encode(id));
    if (!strcmp(expected, @encode(GrantHandler)))
        return !strcmp(type, "@") || !strncmp(type, "@?", 2);
    if (!strcmp(expected, @encode(BOOL))) return !strcmp(type, "c") || !strcmp(type, "B");
    if (!strcmp(expected, @encode(NSInteger)) || !strcmp(expected, @encode(NSUInteger)))
        return !strcmp(type, @encode(NSInteger)) || !strcmp(type, @encode(NSUInteger));
    if (strcmp(expected, @encode(CGRect))) return NO;

    // CGRect, CGPoint and CGSize tags can vary. Require the same nested
    // structures and floating-point fields before installing a screen getter.
    while (*type && *expected) {
        if (*type == '"') {
            const char *end = strchr(type + 1, '"');
            if (!end) return NO;
            type = end + 1;
            continue;
        }
        if (*type != *expected) return NO;
        if (*type == '{') {
            type = strchr(type, '=');
            expected = strchr(expected, '=');
            if (!type || !expected) return NO;
        }
        ++type;
        ++expected;
    }
    return !*type && !*expected;
}

static void checkMethod(Method method, const char *result, const char *const args[]) {
    unsigned count = 0;
    while (args && args[count]) ++count;
    if (!method || !method_getImplementation(method) || !method_getTypeEncoding(method) ||
        method_getNumberOfArguments(method) != count + 2)
        _exit(75);
    char type[256] = {0};
    method_getReturnType(method, type, sizeof(type) - 1);
    if (!compatible(type, result)) _exit(75);
    for (unsigned i = 0; i < count + 2; ++i) {
        method_getArgumentType(method, i, type, sizeof(type) - 1);
        if (i == 0 && !strcmp(type, @encode(Class))) continue;
        const char *expected = i == 0 ? @encode(id) : i == 1 ? @encode(SEL) : args[i - 2];
        if (!compatible(type, expected)) _exit(75);
    }
}

// Frameworks are optional and can load after the constructor. An absent
// selector stays eligible for the next pass. Never install an incompatible
// implementation or silently forward a mismatched request to the host.
static void adapter(NSString *type, NSString *selector, BOOL classMethod,
                    const char *result, const char *const args[], id block) {
    Class target = NSClassFromString(type);
    if (!target) return;
    Method method = class_getInstanceMethod(classMethod ? object_getClass(target) : target,
                                           NSSelectorFromString(selector));
    if (!method) return;
    checkMethod(method, result, args);
    put(type, selector, classMethod, block);
}

#define ARGS(...) ((const char *const[]){__VA_ARGS__, NULL})
#define HANDLER @encode(GrantHandler)

static NSString *capturePermission(NSString *mediaType) {
    return [mediaType isEqual:@"soun"] ? @"microphone" : @"camera";
}

static NSInteger recordPermission(void) {
    NSString *state = P(@"microphone");
    if ([state isEqual:@"granted"]) return 'grnt';
    if ([state isEqual:@"denied"]) return 'deny';
    return 'undt';
}

static void installCapture(void) {
    adapter(@"AVCaptureDevice", @"authorizationStatusForMediaType:", YES,
            @encode(NSInteger), ARGS(@encode(id)), ^NSInteger(__unused id receiver, NSString *media) {
        return st(capturePermission(media), 3);
    });
    adapter(@"AVCaptureDevice", @"requestAccessForMediaType:completionHandler:", YES,
            @encode(void), ARGS(@encode(id), HANDLER), ^(__unused id receiver, NSString *media, GrantHandler reply) {
        NSString *key = capturePermission(media);
        ask(key, nil, ^{ reply(yes(key)); });
    });
    adapter(@"AVAudioApplication", @"recordPermission", NO, @encode(NSInteger), NULL,
            ^NSInteger(__unused id receiver) { return recordPermission(); });
    adapter(@"AVAudioSession", @"recordPermission", NO, @encode(NSUInteger), NULL,
            ^NSUInteger(__unused id receiver) { return (NSUInteger)recordPermission(); });
    void (^request)(id, GrantHandler) = ^(__unused id receiver, GrantHandler reply) {
        ask(@"microphone", nil, ^{ reply(yes(@"microphone")); });
    };
    adapter(@"AVAudioApplication", @"requestRecordPermissionWithCompletionHandler:", YES,
            @encode(void), ARGS(HANDLER), request);
    adapter(@"AVAudioSession", @"requestRecordPermission:", NO, @encode(void), ARGS(HANDLER), request);
}

// Read access already allows additions. Legacy and add-only callers cannot
// distinguish limited access from full authorization.
static NSString *photoPermission(NSInteger level) {
    return level == 1 && !yes(@"photos") ? @"photos-add" : @"photos";
}

static NSInteger photoStatus(NSString *key, BOOL limitedSupported) {
    NSInteger status = st(key, 3);
    return limitedSupported ? status : MIN(3, status);
}

static void installPhotos(void) {
    NSString *library = @"PHPhotoLibrary";
    adapter(library, @"authorizationStatus", YES, @encode(NSInteger), NULL,
            ^NSInteger(__unused id receiver) { return photoStatus(@"photos", NO); });
    adapter(library, @"authorizationStatusForAccessLevel:", YES, @encode(NSInteger),
            ARGS(@encode(NSInteger)), ^NSInteger(__unused id receiver, NSInteger level) {
        return photoStatus(photoPermission(level), level != 1);
    });
    adapter(library, @"requestAuthorization:", YES, @encode(void), ARGS(HANDLER),
            ^(__unused id receiver, StatusHandler reply) {
        ask(@"photos", nil, ^{ reply(photoStatus(@"photos", NO)); });
    });
    adapter(library, @"requestAuthorizationForAccessLevel:handler:", YES,
            @encode(void), ARGS(@encode(NSInteger), HANDLER),
            ^(__unused id receiver, NSInteger level, StatusHandler reply) {
        NSString *key = photoPermission(level);
        ask(key, nil, ^{ reply(photoStatus(key, level != 1)); });
    });
}

static NSError *contactError(void) {
    return yes(@"contacts") ? nil : [NSError errorWithDomain:@"CNErrorDomain" code:100 userInfo:nil];
}

static void installContacts(void) {
    NSString *store = @"CNContactStore";
    adapter(store, @"authorizationStatusForEntityType:", YES, @encode(NSInteger),
            ARGS(@encode(NSInteger)), ^NSInteger(__unused id receiver, __unused NSInteger entity) {
        return st(@"contacts", 3);
    });
    adapter(store, @"requestAccessForEntityType:completionHandler:", NO, @encode(void),
            ARGS(@encode(NSInteger), HANDLER), ^(__unused id receiver, __unused NSInteger entity, AccessHandler reply) {
        ask(@"contacts", nil, ^{
            NSError *error = contactError();
            reply(error == nil, error);
        });
    });
    // A granted app sees an empty address book. Never enumerate host data.
    adapter(store, @"enumerateContactsWithFetchRequest:error:usingBlock:", NO, @encode(BOOL),
            ARGS(@encode(id), @encode(ErrorOutput), HANDLER),
            ^BOOL(__unused id receiver, __unused id request, ErrorOutput error, __unused ContactVisitor visitor) {
        NSError *failure = contactError();
        if (error) *error = failure;
        return failure == nil;
    });
    adapter(store, @"unifiedContactsMatchingPredicate:keysToFetch:error:", NO, @encode(id),
            ARGS(@encode(id), @encode(id), @encode(ErrorOutput)),
            ^NSArray *(__unused id receiver, __unused id predicate, __unused id keys, ErrorOutput error) {
        NSError *failure = contactError();
        if (error) *error = failure;
        return failure ? nil : @[];
    });
}

static void requestEvents(NSString *key, NSString *kind, AccessHandler reply) {
    if ([P(key) isEqual:@"undetermined"] && !ask_reason(key, kind)) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            reply(NO, [NSError errorWithDomain:@"EKCADErrorDomain" code:1015 userInfo:nil]);
        });
        return;
    }
    ask(key, kind, ^{
        reply([kind isEqual:@"add"] ? yes(key) : [P(key) isEqual:@"granted"], nil);
    });
}

static void installEvents(void) {
    NSString *store = @"EKEventStore";
    adapter(store, @"authorizationStatusForEntityType:", YES, @encode(NSInteger),
            ARGS(@encode(NSUInteger)), ^NSInteger(__unused id receiver, NSUInteger entity) {
        return st(entity ? @"reminders" : @"calendar", 3);
    });
    adapter(store, @"requestFullAccessToEventsWithCompletion:", NO, @encode(void), ARGS(HANDLER),
            ^(__unused id receiver, AccessHandler reply) { requestEvents(@"calendar", nil, reply); });
    adapter(store, @"requestWriteOnlyAccessToEventsWithCompletion:", NO, @encode(void), ARGS(HANDLER),
            ^(__unused id receiver, AccessHandler reply) { requestEvents(@"calendar", @"add", reply); });
    adapter(store, @"requestFullAccessToRemindersWithCompletion:", NO, @encode(void), ARGS(HANDLER),
            ^(__unused id receiver, AccessHandler reply) { requestEvents(@"reminders", nil, reply); });
    adapter(store, @"requestAccessToEntityType:completion:", NO, @encode(void),
            ARGS(@encode(NSUInteger), HANDLER), ^(__unused id receiver, NSUInteger entity, AccessHandler reply) {
        requestEvents(entity ? @"reminders" : @"calendar", @"old", reply);
    });
}

static void installNotifications(void) {
    NSString *center = @"UNUserNotificationCenter";
    adapter(center, @"requestAuthorizationWithOptions:completionHandler:", NO, @encode(void),
            ARGS(@encode(NSUInteger), HANDLER), ^(__unused id receiver, NSUInteger options, AccessHandler reply) {
        const NSUInteger provisional = 1 << 6;
        if ((options & provisional) && [P(@"notifications") isEqual:@"undetermined"])
            keep(@"notifications", @"provisional");
        ask(@"notifications", nil, ^{ reply(yes(@"notifications"), nil); });
    });
    adapter(@"UNNotificationSettings", @"authorizationStatus", NO, @encode(NSInteger), NULL,
            ^NSInteger(__unused id receiver) {
        NSString *state = P(@"notifications");
        if ([state isEqual:@"provisional"]) return 3;
        if ([state isEqual:@"denied"]) return 1;
        return [state isEqual:@"granted"] ? 2 : 0;
    });

    // Local requests live for this app process only. Take a snapshot under
    // the lock and run app completions outside it. Nothing is delivered.
    static NSMutableDictionary<NSString *, id> *pending;
    if (!pending) pending = [NSMutableDictionary new];
    adapter(center, @"addNotificationRequest:withCompletionHandler:", NO, @encode(void),
            ARGS(@encode(id), HANDLER), ^(__unused id receiver, id request, void (^reply)(NSError *)) {
        BOOL allowed = yes(@"notifications");
        if (allowed) {
            NSString *identifier = [request valueForKey:@"identifier"];
            @synchronized (pending) { pending[identifier] = request; }
        }
        if (reply) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                reply(allowed ? nil : [NSError errorWithDomain:@"UNErrorDomain" code:1 userInfo:nil]);
            });
        }
    });
    adapter(center, @"getPendingNotificationRequestsWithCompletionHandler:", NO, @encode(void),
            ARGS(HANDLER), ^(__unused id receiver, void (^reply)(NSArray *)) {
        NSArray *requests;
        @synchronized (pending) { requests = pending.allValues; }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ reply(requests); });
    });
    adapter(center, @"removeAllPendingNotificationRequests", NO, @encode(void), NULL,
            ^(__unused id receiver) {
        @synchronized (pending) { [pending removeAllObjects]; }
    });
    adapter(center, @"removePendingNotificationRequestsWithIdentifiers:", NO, @encode(void),
            ARGS(@encode(id)), ^(__unused id receiver, NSArray *identifiers) {
        @synchronized (pending) { [pending removeObjectsForKeys:identifiers]; }
    });
}

static void installTracking(void) {
    adapter(@"ATTrackingManager", @"trackingAuthorizationStatus", YES, @encode(NSUInteger), NULL,
            ^NSUInteger(__unused id receiver) { return (NSUInteger)st(@"tracking", 3); });
    adapter(@"ATTrackingManager", @"requestTrackingAuthorizationWithCompletionHandler:", YES,
            @encode(void), ARGS(HANDLER), ^(__unused id receiver, void (^reply)(NSUInteger)) {
        ask(@"tracking", nil, ^{ reply((NSUInteger)st(@"tracking", 3)); });
    });
}

static void installMotion(void) {
    NSString *manager = @"CMMotionActivityManager";
    adapter(manager, @"isActivityAvailable", YES, @encode(BOOL), NULL,
            ^BOOL(__unused id receiver) { return YES; });
    adapter(manager, @"authorizationStatus", YES, @encode(NSInteger), NULL,
            ^NSInteger(__unused id receiver) { return st(@"motion", 3); });
    // The first query is the authorization request. Deliver the empty result
    // or denial on the queue chosen by the app.
    adapter(manager, @"queryActivityStartingFromDate:toDate:toQueue:withHandler:", NO,
            @encode(void), ARGS(@encode(id), @encode(id), @encode(id), HANDLER),
            ^(__unused id receiver, __unused NSDate *start, __unused NSDate *end,
              NSOperationQueue *queue, void (^reply)(NSArray *, NSError *)) {
        ask(@"motion", nil, ^{
            BOOL allowed = yes(@"motion");
            [queue ?: NSOperationQueue.mainQueue addOperationWithBlock:^{
                if (allowed) reply(@[], nil);
                else reply(nil, [NSError errorWithDomain:@"CMErrorDomain" code:105 userInfo:nil]);
            }];
        });
    });
}

static void installSpeech(void) {
    adapter(@"SFSpeechRecognizer", @"authorizationStatus", YES, @encode(NSInteger), NULL,
            ^NSInteger(__unused id receiver) {
        NSString *state = P(@"speech");
        if ([state isEqual:@"granted"]) return 3;
        return [state isEqual:@"denied"] ? 1 : 0;
    });
    adapter(@"SFSpeechRecognizer", @"requestAuthorization:", YES, @encode(void),
            ARGS(HANDLER), ^(__unused id receiver, StatusHandler reply) {
        ask(@"speech", nil, ^{ reply(yes(@"speech") ? 3 : 1); });
    });
}

// UIKit needs the real display for window placement. Only direct callers in
// the prepared app see the profile, with native pixels always in portrait.
extern double phW, phH;
extern BOOL phLand;
typedef CGRect (*ScreenGetter)(UIScreen *, SEL);
static ScreenGetter displayBounds, displayNativeBounds;

static BOOL calledByApp(void *address) {
    Dl_info image;
    return dladdr(address, &image) && image.dli_fname && strstr(image.dli_fname, "/app.app/");
}

static CGRect phoneBounds(UIScreen *screen, SEL selector) {
    if (!calledByApp(__builtin_return_address(0))) return displayBounds(screen, selector);
    return phLand ? CGRectMake(0, 0, phH, phW) : CGRectMake(0, 0, phW, phH);
}

static CGRect phoneNativeBounds(UIScreen *screen, SEL selector) {
    if (!calledByApp(__builtin_return_address(0))) return displayNativeBounds(screen, selector);
    CGFloat scale = appsim_profile_scale();
    return CGRectMake(0, 0, phW * scale, phH * scale);
}

static void installScreen(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method bounds = class_getInstanceMethod(UIScreen.class, @selector(bounds));
        Method native = class_getInstanceMethod(UIScreen.class, @selector(nativeBounds));
        checkMethod(bounds, @encode(CGRect), NULL);
        checkMethod(native, @encode(CGRect), NULL);
        displayBounds = (ScreenGetter)method_getImplementation(bounds);
        displayNativeBounds = (ScreenGetter)method_getImplementation(native);
        method_setImplementation(bounds, (IMP)phoneBounds);
        method_setImplementation(native, (IMP)phoneNativeBounds);
    });
}

static void installDevice(void) {
    // The memory board constructor in simulation.m runs later and owns the
    // factories. The registration set prevents late images undoing its hooks.
    adapter(@"UIPasteboard", @"generalPasteboard", YES, @encode(id), NULL,
            ^UIPasteboard *(__unused id receiver) {
        static dispatch_once_t once;
        static UIPasteboard *board;
        dispatch_once(&once, ^{
            NSString *name = [NSString stringWithFormat:@"appsim.%d", getpid()];
            board = [UIPasteboard pasteboardWithName:name create:YES];
        });
        return board;
    });
    if (!getenv("APPSIM_PHONE")) return;
    installScreen();
    BOOL tablet = appsim_profile_idiom() == UIUserInterfaceIdiomPad;
    NSString *model = tablet ? @"iPad" : @"iPhone";
    adapter(@"UIDevice", @"model", NO, @encode(id), NULL,
            ^NSString *(__unused id receiver) { return model; });
    adapter(@"UIDevice", @"localizedModel", NO, @encode(id), NULL,
            ^NSString *(__unused id receiver) { return model; });
    adapter(@"UIDevice", @"systemName", NO, @encode(id), NULL,
            ^NSString *(__unused id receiver) { return tablet ? @"iPadOS" : @"iOS"; });
}

static void install(void) {
    @synchronized (done) {
        installCapture();
        installPhotos();
        installContacts();
        installEvents();
        installNotifications();
        installTracking();
        installMotion();
        installSpeech();
        appsim_location_install(put);
        installDevice();
    }
}

// dyld invokes this for existing images too. Coalesce bursts and keep class
// lookup and registration on the main queue outside the loader callback.
static void imageAdded(__unused const struct mach_header *image, __unused intptr_t slide) {
    static _Atomic bool scheduled;
    if (atomic_exchange(&scheduled, true)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&scheduled, false);
        install();
    });
}

__attribute__((constructor)) static void installPermissionAdapters(void) {
    if (!getenv("APPSIM_SOCK")) return;
    @autoreleasepool {
        if (!appsim_permissions_load()) _exit(77);
        done = [NSMutableSet new];
        install();
        _dyld_register_func_for_add_image(imageAdded);
    }
}
