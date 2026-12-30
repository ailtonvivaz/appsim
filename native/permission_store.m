#import "permission_store.h"
#import "state_file.h"
#include <string.h>

typedef NSDictionary<NSString *, NSString *> PermissionMap;
enum { maxBytes = 4096 };

// One store per app process. Hold the lock through publication so concurrent
// permission completions cannot overwrite each other's changes.
static AppsimStateFile *store;
static PermissionMap *current;

static NSObject *storeLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

NSArray<NSString *> *appsim_permission_names(void) {
    static NSArray *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[@"camera", @"microphone", @"photos", @"photos-add", @"contacts", @"calendar",
                  @"reminders", @"location", @"motion", @"notifications", @"tracking", @"speech"];
    });
    return names;
}

BOOL appsim_permission_valid(NSString *name, NSString *value) {
    if (![name isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) return NO;
    if (![name isEqual:@"*"] && ![appsim_permission_names() containsObject:name]) return NO;
    if ([@[@"granted", @"denied", @"undetermined"] containsObject:value]) return YES;
    if ([name isEqual:@"location"])
        return [@[@"once", @"always", @"granted_approximate"] containsObject:value];
    if ([name isEqual:@"notifications"]) return [value isEqual:@"provisional"];
    return [value isEqual:@"limited"] && [@[@"photos", @"contacts", @"calendar"] containsObject:name];
}

static PermissionMap *defaults(void) {
    static PermissionMap *values;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *initial = [@{@"*": @"undetermined"} mutableCopy];
        for (NSString *name in appsim_permission_names()) initial[name] = @"undetermined";
        values = [initial copy];
    });
    return values;
}

// The old writer emits a flat JSON object of literal ASCII tokens. Consume
// that grammar strictly, including duplicate keys which a JSON dictionary
// would otherwise hide. No token in either vocabulary requires escaping.
static BOOL take(const char **cursor, char expected) {
    *cursor += strspn(*cursor, " \t\r\n");
    if (**cursor != expected) return NO;
    ++*cursor;
    return YES;
}

static NSString *token(const char **cursor) {
    if (!take(cursor, '"')) return nil;
    const char *end = strchr(*cursor, '"');
    if (!end || end == *cursor || end - *cursor > 32) return nil;
    NSString *word = [[NSString alloc] initWithBytes:*cursor length:end - *cursor encoding:NSASCIIStringEncoding];
    *cursor = end + 1;
    return word;
}

static PermissionMap *decode(NSData *data) {
    if (!data.length) return defaults(); // Only a missing file produces empty data.
    if (memchr(data.bytes, 0, data.length)) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
    const char *cursor = text.UTF8String;
    if (!cursor || !take(&cursor, '{')) return nil;
    NSMutableDictionary *fields = [NSMutableDictionary new];
    if (!take(&cursor, '}')) {
        do {
            NSString *name = token(&cursor);
            if (!name || fields[name] || !take(&cursor, ':')) return nil;
            NSString *value = token(&cursor);
            if (!value || [name isEqual:@"*"] || [value isEqual:@"once"]) return nil;
            if ([name isEqual:@"location-accuracy"]) {
                if (![value isEqual:@"approximate"]) return nil;
            } else if (!appsim_permission_valid(name, value)) return nil;
            fields[name] = value;
        } while (take(&cursor, ','));
        if (!take(&cursor, '}')) return nil;
    }
    if (!take(&cursor, '\0')) return nil;
    if (fields[@"location-accuracy"]) {
        // A legacy upgrade could retain reduced accuracy alongside "always".
        // Preserve reduced precision and choose the narrower protocol grant.
        if (![fields[@"location"] isEqual:@"granted"] && ![fields[@"location"] isEqual:@"always"]) return nil;
        fields[@"location"] = @"granted_approximate";
        [fields removeObjectForKey:@"location-accuracy"];
    }
    NSMutableDictionary *values = [defaults() mutableCopy];
    [values addEntriesFromDictionary:fields];
    return [values copy];
}

static PermissionMap *persistent(PermissionMap *values) {
    NSMutableDictionary *fields = [NSMutableDictionary new];
    for (NSString *name in appsim_permission_names()) {
        NSString *value = values[name];
        if ([value isEqual:@"once"] || [value isEqual:@"undetermined"]) continue;
        if ([value isEqual:@"granted_approximate"]) {
            fields[@"location-accuracy"] = @"approximate";
            value = @"granted";
        }
        fields[name] = value;
    }
    return fields;
}

BOOL appsim_permissions_load(void) {
    @synchronized (storeLock()) {
        store = [[AppsimStateFile alloc] initWithName:@"permissions.json" maxBytes:maxBytes];
        current = store ? decode(store.image) : nil;
        if (!current) store = nil;
        return current != nil;
    }
}

PermissionMap *appsim_permissions_current(void) {
    @synchronized (storeLock()) {
        return current ?: defaults();
    }
}

typedef void (*CancelHook)(void);
static CancelHook microphoneRevoked, motionRevoked, notificationsRevoked;
void appsim_motion_on_revoke(CancelHook cancel) {
    @synchronized (storeLock()) { motionRevoked = cancel; }
}
void appsim_notifications_on_revoke(CancelHook cancel) {
    @synchronized (storeLock()) { notificationsRevoked = cancel; }
}
void appsim_microphone_on_revoke(void (*cancel)(void)) {
    @synchronized (storeLock()) {
        microphoneRevoked = cancel;
    }
}

BOOL appsim_while_microphone_granted(BOOL (^operation)(void)) {
    @synchronized (storeLock()) {
        return [current[@"microphone"] isEqual:@"granted"] && operation();
    }
}

BOOL appsim_permissions_change(NSString *name, NSString *value) {
    if (![name isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) return NO;
    name = [name copy];
    value = [value copy];
    if (!appsim_permission_valid(name, value)) return NO;
    CancelHook cancel = NULL, stopMotion = NULL, dropNotification = NULL;
    @synchronized (storeLock()) {
        if (!current || ![store unchanged]) return NO;
        NSMutableDictionary *next = [current mutableCopy];
        if ([name isEqual:@"*"] && [value isEqual:@"undetermined"])
            [next setDictionary:defaults()];
        else
            next[name] = value;
        PermissionMap *fields = persistent(next);
        if (![fields isEqualToDictionary:persistent(current)]) {
            NSData *encoded = [NSJSONSerialization dataWithJSONObject:fields options:NSJSONWritingSortedKeys error:NULL];
            if (![store publish:encoded]) return NO;
        }
        if ([current[@"microphone"] isEqual:@"granted"] &&
            ![next[@"microphone"] isEqual:@"granted"]) cancel = microphoneRevoked;
        if ([current[@"motion"] isEqual:@"granted"] &&
            ![next[@"motion"] isEqual:@"granted"]) stopMotion = motionRevoked;
        if ([current[@"notifications"] isEqual:@"granted"] &&
            ![next[@"notifications"] isEqual:@"granted"]) dropNotification = notificationsRevoked;
        current = [next copy];
    }
    // Cancellation callbacks may consult the grant again. Release the store first.
    if (cancel) cancel();
    if (stopMotion) stopMotion();
    if (dropNotification) dropNotification();
    return YES;
}
