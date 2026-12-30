#import "permission_requests.h"
#import "permission_store.h"
#import "location.h"

#include <unistd.h>

extern void ask_show(NSString *, NSString *, void (^)(NSString *));
extern void ask_answer(NSString *, NSString *);
extern NSArray *ask_waiting(void);

NSArray<NSString *> *appsim_pending_permissions(void) {
    return [ask_waiting() copy] ?: @[];
}

// Only the main queue answers or presents a sheet. Persist first, including
// when a driver answers a sheet by setting the named permission directly.
static BOOL save(NSString *key, NSString *value) {
    // Even an identical choice must verify that the backing state still
    // belongs to this run. The store avoids a redundant publication.
    if (!appsim_permissions_change(key, value)) return NO;
    if ([key isEqual:@"location"]) appsim_location_changed();
    return YES;
}

BOOL appsim_answer_permission(NSString *key, NSString *choice) {
    if ([key isEqual:@"*"]) {
        // Resetting an already undetermined default also resets the services.
        if (!appsim_permissions_change(key, choice)) return NO;
        if ([choice isEqual:@"undetermined"]) appsim_location_changed();
    } else if (!save(key, choice)) {
        return NO;
    }
    if (![choice isEqual:@"undetermined"]) ask_answer(key, choice);
    return YES;
}

void appsim_request_permission(NSString *key, NSString *kind, void (^completion)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // A location request can reach this turn after the service was
        // disabled. It must neither present a sheet nor consume a policy.
        if ([key isEqual:@"location"] && !appsim_location_services_enabled()) return;
        void (^finish)(void) = ^{
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), completion);
        };
        // Settings can change between the request and this UI turn.
        NSDictionary *current = appsim_permissions_current();
        if (![current[key] isEqual:@"undetermined"] && ![kind isEqual:@"upgrade"]) {
            finish();
            return;
        }
        if (!ask_reason(key, kind)) {
            // A location request without a usage description is ignored.
            // Other guarded APIs reject this before reaching the sheet.
            if ([key isEqual:@"location"]) return;
            abort();
        }
        void (^receive)(NSString *) = ^(NSString *choice) {
            // A direct answer has already committed this value. Taps and
            // automatic replies still have to commit before invoking app code.
            if (!save(key, choice)) _exit(77);
            finish();
        };
        if (![current[@"*"] isEqual:@"undetermined"]) receive(current[@"*"]);
        else ask_show(key, kind, receive);
    });
}
