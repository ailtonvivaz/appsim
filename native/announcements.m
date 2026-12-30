#import "announcements.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { Capacity = 64, PageSize = 16, TextLimit = 512, RetentionMS = 60000 };

typedef struct {
    uint64_t id, elapsed;
    uint16_t length;
    bool truncated;
    UInt8 text[TextLimit];
} Entry;

typedef struct {
    uint64_t start, newest, overwritten, expired;
    size_t count;
    Entry entries[Capacity];
} Announcements;

_Static_assert(sizeof(Announcements) < 36 * 1024, "announcement storage budget");
static _Atomic(Announcements *) installed;
static os_unfair_lock ringLock = OS_UNFAIR_LOCK_INIT;
static dispatch_source_t expiry;
static _Thread_local bool observing;

static uint64_t nowMS(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / NSEC_PER_MSEC;
}

// Under ringLock. Return the time until the next eviction, or zero when idle.
static uint64_t expire(Announcements *ring, uint64_t elapsed) {
    while (ring->count) {
        Entry *first = &ring->entries[(ring->newest - ring->count) % Capacity];
        uint64_t age = elapsed - first->elapsed;
        if (age < RetentionMS) return RetentionMS - age;
        memset_s(first, sizeof *first, 0, sizeof *first);
        --ring->count;
        ++ring->expired;
    }
    return 0;
}

// Dispatch's relative clock can pause during sleep. Recheck continuous time
// at least once per awake second while nonempty, and on every read and write.
static void scheduleExpiry(uint64_t wait) {
    if (!wait) return;
    dispatch_time_t when = dispatch_time(DISPATCH_TIME_NOW, MIN(wait, 1000) * NSEC_PER_MSEC);
    dispatch_source_set_timer(expiry, when, DISPATCH_TIME_FOREVER, 0);
}

BOOL appsim_announcements_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Announcements *ring = calloc(1, sizeof *ring);
        if (!ring) return;
        expiry = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (!expiry) {
            free(ring);
            return;
        }
        ring->start = nowMS();
        dispatch_source_set_event_handler(expiry, ^{
            os_unfair_lock_lock(&ringLock);
            scheduleExpiry(expire(ring, nowMS() - ring->start));
            os_unfair_lock_unlock(&ringLock);
        });
        dispatch_activate(expiry);
        atomic_store(&installed, ring);
    });
    return atomic_load(&installed) != NULL;
}

// Bound the requested UTF-16 span as well as the encoded size. Two extra
// units cover the first scalar beyond an all-ASCII prefix, even for a pair.
static bool copyText(id argument, Entry *entry) {
    if ([argument isKindOfClass:NSAttributedString.class]) argument = [argument string];
    if (![argument isKindOfClass:NSString.class]) return false;
    NSString *text = argument;
    NSUInteger length = text.length;
    CFIndex units = (CFIndex)MIN(length, TextLimit + 2);
    if (!units) return false;
    CFIndex bytes = 0;
    CFIndex consumed = CFStringGetBytes((__bridge CFStringRef)text, CFRangeMake(0, units),
                                        kCFStringEncodingUTF8, 0, false, entry->text, TextLimit, &bytes);
    if (consumed <= 0 || consumed > units || bytes <= 0 || bytes > TextLimit ||
        memchr(entry->text, 0, (size_t)bytes)) return false;
    if (consumed < units) {
        // A short conversion can also indicate invalid UTF-16. Only accept
        // truncation when the next complete scalar would exceed the budget.
        unichar next = [text characterAtIndex:(NSUInteger)consumed];
        if (!next || CFStringIsSurrogateLowCharacter(next)) return false;
        int needed = next < 0x80 ? 1 : next < 0x800 ? 2 : 3;
        if (CFStringIsSurrogateHighCharacter(next)) {
            if (consumed + 1 >= units ||
                !CFStringIsSurrogateLowCharacter([text characterAtIndex:(NSUInteger)consumed + 1]))
                return false;
            needed = 4;
        }
        if (bytes + needed <= TextLimit) return false;
        entry->truncated = true;
    }
    entry->length = (uint16_t)bytes;
    return true;
}

static void record(Announcements *ring, Entry *entry) {
    os_unfair_lock_lock(&ringLock);
    entry->elapsed = nowMS() - ring->start;
    expire(ring, entry->elapsed);
    if (!ring->count) scheduleExpiry(RetentionMS);
    if (ring->count == Capacity) ++ring->overwritten;
    else ++ring->count;
    entry->id = ++ring->newest;
    ring->entries[(entry->id - 1) % Capacity] = *entry;
    os_unfair_lock_unlock(&ringLock);
}

static void observePost(UIAccessibilityNotifications notification, id argument) {
    Announcements *ring = atomic_load(&installed);
    if (ring && notification == UIAccessibilityAnnouncementNotification && !observing) {
        observing = true;
        Entry entry = {0};
        @try {
            @autoreleasepool {
                if (copyText(argument, &entry)) record(ring, &entry);
            }
        } @catch (...) {
            // A custom string may throw. Observation must not change delivery.
        } @finally {
            memset_s(&entry, sizeof entry, 0, sizeof entry);
            observing = false;
        }
    }
    // dyld keeps the original binding in this image. Always forward the
    // original object, including attributes, other notifications and nil.
    UIAccessibilityPostNotification(notification, argument);
}

_Static_assert(__builtin_types_compatible_p(__typeof__(observePost), __typeof__(UIAccessibilityPostNotification)),
               "accessibility post signature mismatch");
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *system; } postHook = {
    (const void *)observePost, (const void *)UIAccessibilityPostNotification
};

NSDictionary *appsim_announcements_read(uint64_t after, NSUInteger limit) {
    Announcements *ring = atomic_load(&installed);
    if (!ring) return @{@"error": @"unsupported"};
    if (!limit || limit > PageSize) return @{@"error": @"invalid_request"};
    Entry page[PageSize];
    size_t count = 0;
    uint64_t next = after;
    os_unfair_lock_lock(&ringLock);
    expire(ring, nowMS() - ring->start);
    uint64_t newest = ring->newest;
    uint64_t oldest = ring->count ? newest - ring->count + 1 : 0;
    uint64_t overwritten = ring->overwritten, expired = ring->expired;
    if (oldest && after < newest) {
        uint64_t cursor = MAX(oldest, after + 1);
        count = (size_t)MIN(limit, newest - cursor + 1);
        for (size_t i = 0; i < count; ++i) page[i] = ring->entries[(cursor + i - 1) % Capacity];
        next = cursor + count - 1;
    }
    os_unfair_lock_unlock(&ringLock);

    // No conversion, object creation or client I/O under the producer lock.
    @try {
        NSMutableArray *entries = [NSMutableArray arrayWithCapacity:count];
        for (size_t i = 0; i < count; ++i) {
            Entry *e = &page[i];
            // Treat an initial byte-order mark as app text, not a file header.
            NSString *text = CFBridgingRelease(CFStringCreateWithBytes(
                NULL, e->text, e->length, kCFStringEncodingUTF8, false));
            if (!text.length) return @{@"error": @"agent_exception"};
            [entries addObject:@{@"id": @(e->id), @"elapsed_ms": @(e->elapsed), @"text": text,
                                 @"truncated": e->truncated ? @YES : @NO}];
        }
        return @{@"partial": @YES, @"oldest": @(oldest), @"next": @(next),
                 @"more": count && next < newest ? @YES : @NO, @"overwritten": @(overwritten),
                 @"expired": @(expired), @"entries": entries};
    } @finally {
        memset_s(page, sizeof page, 0, sizeof page);
    }
}
