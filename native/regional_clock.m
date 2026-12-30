// An app-local Foundation clock. Deadlines, leases, tracing, animations and
// scheduling keep their ordinary clocks. Never replace libc or Mach clocks.
#import "regional_clock.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const uint64_t maxUnixMS = 7258118399999ULL;
typedef enum { ClockReal, ClockFixed, ClockRunning } ClockMode;
typedef struct {
    ClockMode mode;
    uint64_t unixMS;
    uint64_t startMS;
} Clock;

// Only the main queue configures the clock. Foundation reads can come from
// any thread. Keep the lock away from dladdr, Foundation and callbacks.
static os_unfair_lock clockLock = OS_UNFAIR_LOCK_INIT;
static Clock current;
static atomic_bool simulated;
static NSString *zoneName, *initialTZ;

static uint64_t monotonicMS(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / NSEC_PER_MSEC;
}

static Clock snapshot(void) {
    os_unfair_lock_lock(&clockLock);
    Clock clock = current;
    os_unfair_lock_unlock(&clockLock);
    return clock;
}

static uint64_t wallMS(Clock clock) {
    if (clock.mode == ClockReal) return clock_gettime_nsec_np(CLOCK_REALTIME) / NSEC_PER_MSEC;
    if (clock.mode == ClockFixed) return clock.unixMS;
    uint64_t elapsed = monotonicMS() - clock.startMS;
    return MIN(maxUnixMS, clock.unixMS + elapsed);
}

static BOOL appReferenceTime(void *caller, double *reference) {
    if (!atomic_load(&simulated)) return NO;
    Dl_info image;
    if (!dladdr(caller, &image) || !image.dli_fname || !strstr(image.dli_fname, "/app.app/")) return NO;
    Clock clock = snapshot();
    if (clock.mode == ClockReal) return NO;
    *reference = wallMS(clock) / 1000.0 - kCFAbsoluteTimeIntervalSince1970;
    return YES;
}

static IMP originalDate, originalNow, originalReference, originalRelativeDate, originalInterval;
// Initializers consume the receiver and return an owned object under ARC.
typedef NSDate *(*DateInit)(NSDate * __attribute__((ns_consumed)), SEL) __attribute__((ns_returns_retained));
typedef NSDate *(*DateRelativeInit)(NSDate * __attribute__((ns_consumed)), SEL, double) __attribute__((ns_returns_retained));
typedef NSDate *(*DateNew)(Class, SEL) __attribute__((ns_returns_retained));
static DateInit originalInit;
static DateRelativeInit originalRelativeInit;
static DateNew originalNew;

static NSDate *appDate(Class cls, SEL sel) {
    double reference;
    if (cls == NSDate.class && appReferenceTime(__builtin_return_address(0), &reference))
        return [NSDate dateWithTimeIntervalSinceReferenceDate:reference];
    IMP original = sel == @selector(now) ? originalNow : originalDate;
    return ((NSDate *(*)(Class, SEL))original)(cls, sel);
}

static NSDate *relativeDate(Class cls, SEL sel, NSTimeInterval interval) {
    double reference;
    if (cls == NSDate.class && appReferenceTime(__builtin_return_address(0), &reference))
        return [NSDate dateWithTimeIntervalSinceReferenceDate:reference + interval];
    return ((NSDate *(*)(Class, SEL, double))originalRelativeDate)(cls, sel, interval);
}

static NSDate * __attribute__((ns_returns_retained)) newDate(Class cls, SEL sel) {
    double reference;
    if (cls == NSDate.class && appReferenceTime(__builtin_return_address(0), &reference))
        return [[NSDate alloc] initWithTimeIntervalSinceReferenceDate:reference];
    return originalNew(cls, sel);
}

static NSDate * __attribute__((ns_returns_retained)) initDate(NSDate * __attribute__((ns_consumed)) date, SEL sel) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference))
        return [date initWithTimeIntervalSinceReferenceDate:reference];
    return originalInit(date, sel);
}

static NSDate * __attribute__((ns_returns_retained)) initRelative(NSDate * __attribute__((ns_consumed)) date,
                                                                 SEL sel, double interval) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference))
        return [date initWithTimeIntervalSinceReferenceDate:reference + interval];
    return originalRelativeInit(date, sel, interval);
}

static double referenceTime(Class cls, SEL sel) {
    double reference;
    if (cls == NSDate.class && appReferenceTime(__builtin_return_address(0), &reference)) return reference;
    return ((double (*)(Class, SEL))originalReference)(cls, sel);
}

static double intervalSinceNow(NSDate *date, SEL sel) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference))
        return date.timeIntervalSinceReferenceDate - reference;
    return ((double (*)(NSDate *, SEL))originalInterval)(date, sel);
}

// Swift Date has its own ABI entry points. Preserve its opaque indirect
// result by invoking Foundation's initializer, with no layout assumptions.
#define SWIFT __attribute__((swiftcall))
#define OUT void *result __attribute__((swift_indirect_result))
#define SELF const void *date __attribute__((swift_context))
extern SWIFT void swiftDate(OUT) __asm__("_$s10Foundation4DateVACycfC");
extern SWIFT void swiftNow(OUT) __asm__("_$s10Foundation4DateV3nowACvgZ");
extern SWIFT void swiftRelative(OUT, double) __asm__("_$s10Foundation4DateV20timeIntervalSinceNowACSd_tcfC");
extern SWIFT void swiftAtReference(OUT, double) __asm__("_$s10Foundation4DateV026timeIntervalSinceReferenceB0ACSd_tcfC");
extern SWIFT double swiftReference(void) __asm__("_$s10Foundation4DateV026timeIntervalSinceReferenceB0SdvgZ");
extern SWIFT double swiftInterval(SELF) __asm__("_$s10Foundation4DateV20timeIntervalSinceNowSdvg");
extern SWIFT double swiftDateReference(SELF) __asm__("_$s10Foundation4DateV026timeIntervalSinceReferenceB0Sdvg");

static SWIFT void appSwiftDate(OUT) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference)) swiftAtReference(result, reference);
    else swiftDate(result);
}

static SWIFT void appSwiftNow(OUT) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference)) swiftAtReference(result, reference);
    else swiftNow(result);
}

static SWIFT void appSwiftRelative(OUT, double interval) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference)) swiftAtReference(result, reference + interval);
    else swiftRelative(result, interval);
}

static SWIFT double appSwiftReference(void) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference)) return reference;
    return swiftReference();
}

static SWIFT double appSwiftInterval(SELF) {
    double reference;
    if (appReferenceTime(__builtin_return_address(0), &reference)) return swiftDateReference(date) - reference;
    return swiftInterval(date);
}

#define INTERPOSE(local, system) \
    _Static_assert(__builtin_types_compatible_p(__typeof__(local), __typeof__(system)), \
                   "interposed function signature mismatch"); \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *replacement, *original; } hook_##system = \
        {(const void *)(local), (const void *)(system)}
INTERPOSE(appSwiftDate, swiftDate);
INTERPOSE(appSwiftNow, swiftNow);
INTERPOSE(appSwiftRelative, swiftRelative);
INTERPOSE(appSwiftReference, swiftReference);
INTERPOSE(appSwiftInterval, swiftInterval);

BOOL appsim_regional_clock_install(void) {
    if (zoneName) return YES;
    const char *tz = getenv("TZ");
    if (tz && !(initialTZ = [NSString stringWithUTF8String:tz])) return NO;
    Method date = class_getClassMethod(NSDate.class, @selector(date));
    Method now = class_getClassMethod(NSDate.class, @selector(now));
    Method reference = class_getClassMethod(NSDate.class, @selector(timeIntervalSinceReferenceDate));
    Method relative = class_getClassMethod(NSDate.class, @selector(dateWithTimeIntervalSinceNow:));
    Method interval = class_getInstanceMethod(NSDate.class, @selector(timeIntervalSinceNow));
    Class allocated = object_getClass([NSDate alloc]);
    Method init = class_getInstanceMethod(allocated, @selector(init));
    Method initOffset = class_getInstanceMethod(allocated, @selector(initWithTimeIntervalSinceNow:));
    Method create = class_getClassMethod(NSDate.class, @selector(new));
    if (!date || !now || !reference || !relative || !interval || !init || !initOffset || !create) return NO;
    originalDate = method_getImplementation(date);
    originalNow = method_getImplementation(now);
    originalReference = method_getImplementation(reference);
    originalRelativeDate = method_getImplementation(relative);
    originalInterval = method_getImplementation(interval);
    originalInit = (DateInit)method_getImplementation(init);
    originalRelativeInit = (DateRelativeInit)method_getImplementation(initOffset);
    originalNew = (DateNew)method_getImplementation(create);
    method_setImplementation(date, (IMP)appDate);
    method_setImplementation(now, (IMP)appDate);
    method_setImplementation(reference, (IMP)referenceTime);
    method_setImplementation(relative, (IMP)relativeDate);
    method_setImplementation(interval, (IMP)intervalSinceNow);
    // Date is a class cluster. Replace only on these classes, even if the
    // original method was inherited from NSObject.
    class_replaceMethod(allocated, @selector(init), (IMP)initDate, method_getTypeEncoding(init));
    class_replaceMethod(allocated, @selector(initWithTimeIntervalSinceNow:), (IMP)initRelative, method_getTypeEncoding(initOffset));
    class_replaceMethod(object_getClass(NSDate.class), @selector(new), (IMP)newDate, method_getTypeEncoding(create));
    zoneName = @"system";
    return YES;
}

// A zone is a database identifier, never a path, POSIX rule or abbreviation.
static BOOL validZone(NSString *name) {
    if (![name isKindOfClass:NSString.class] || !name.length || name.length > 64) return NO;
    if ([name isEqualToString:@"system"]) return YES;
    if (![name isEqualToString:@"UTC"] && ![name isEqualToString:@"GMT"] && ![name containsString:@"/"]) return NO;
    BOOL start = YES;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        BOOL letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        BOOL separator = c == '/';
        BOOL other = (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '+';
        if (!letter && (start || !(separator || other))) return NO;
        start = c == '/';
    }
    return !start && [NSTimeZone timeZoneWithName:name] != nil;
}

static BOOL updateZone(NSString *name) {
    NSString *value = [name isEqualToString:@"system"] ? initialTZ : name;
    int status = value ? setenv("TZ", value.UTF8String, 1) : unsetenv("TZ");
    if (status) return NO;
    tzset();
    [NSTimeZone resetSystemTimeZone];
    return YES;
}

static BOOL validAnchor(NSNumber *value) {
    return [value isKindOfClass:NSNumber.class]
        && CFGetTypeID((__bridge CFTypeRef)value) == CFNumberGetTypeID()
        && !CFNumberIsFloatType((__bridge CFNumberRef)value)
        && value.unsignedLongLongValue <= maxUnixMS;
}

// Return a short display value and never a raw location or a system clock
// identifier. Use exactly the same wall clock and zone as the app report.
// Resolve the offset at this instant, including on either side of a DST jump.
NSString *appsim_regional_clock_status_time(void) {
    if (!zoneName) return nil;
    uint64_t now = wallMS(snapshot());
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:now / 1000.0];
    NSInteger offset = [NSTimeZone.systemTimeZone secondsFromGMTForDate:date];
    int64_t local = (int64_t)(now / 1000) + offset;
    int minutes = (int)(((local % 86400 + 86400) % 86400) / 60);
    int hour = minutes / 60;
    const char *language = getenv("APPSIM_LANGUAGE");
    if (language && !strcmp(language, "en-US")) {
        return [NSString stringWithFormat:@"%d:%02d", (hour + 11) % 12 + 1, minutes % 60];
    }
    return [NSString stringWithFormat:@"%02d:%02d", hour, minutes % 60];
}

static NSDictionary *report(void) {
    Clock clock = snapshot();
    uint64_t now = wallMS(clock);
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:now / 1000.0];
    NSInteger offset = [NSTimeZone.systemTimeZone secondsFromGMTForDate:date];
    return @{@"mode": clock.mode == ClockReal ? @"real" : clock.mode == ClockFixed ? @"fixed" : @"running",
             @"time_zone": zoneName, @"unix_ms": @(now), @"offset_seconds": @(offset)};
}

NSDictionary *appsim_regional_clock_command(NSDictionary *request) {
    BOOL read = [request[@"cmd"] isEqual:@"regional_clock"];
    if (!read && ![request[@"cmd"] isEqual:@"set_regional_clock"]) return nil;
    if (!zoneName) return @{@"error": @"unsupported"};
    NSDictionary *invalid = @{@"error": @"invalid_request"};
    for (NSString *key in request) {
        if ([key isEqual:@"cmd"] || [key isEqual:@"deadline"] || [key isEqual:@"sequence"] || [key isEqual:@"readOnly"]) continue;
        if (read || !([key isEqual:@"mode"] || [key isEqual:@"unix_ms"] || [key isEqual:@"time_zone"])) return invalid;
    }
    if (read) return report();
    NSString *mode = request[@"mode"], *zone = request[@"time_zone"];
    NSNumber *anchor = request[@"unix_ms"];
    if ((!zone && !mode) || (zone && !validZone(zone))) return invalid;
    Clock next = {0};
    if ([mode isEqual:@"fixed"] || [mode isEqual:@"running"]) {
        if (!validAnchor(anchor)) return invalid;
        next.mode = [mode isEqual:@"fixed"] ? ClockFixed : ClockRunning;
        next.unixMS = anchor.unsignedLongLongValue;
    } else if (anchor || (mode && ![mode isEqual:@"real"])) {
        return invalid;
    }

    BOOL changedZone = zone && ![zoneName isEqualToString:zone];
    if (changedZone) {
        if (!updateZone(zone)) return @{@"error": @"unsupported"};
        // tzset has no status result. Avoid acknowledging a silent fallback
        // if the process cannot load the selected time zone.
        if (![zone isEqualToString:@"system"] &&
            ![NSTimeZone.systemTimeZone isEqualToTimeZone:[NSTimeZone timeZoneWithName:zone]]) {
            updateZone(zoneName);
            return @{@"error": @"unsupported"};
        }
        zoneName = [zone copy];
    }
    if (mode) {
        next.startMS = monotonicMS();
        os_unfair_lock_lock(&clockLock);
        current = next;
        atomic_store(&simulated, next.mode != ClockReal);
        os_unfair_lock_unlock(&clockLock);
    }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (changedZone) [center postNotificationName:NSSystemTimeZoneDidChangeNotification object:nil];
    if (changedZone || mode)
        [center postNotificationName:UIApplicationSignificantTimeChangeNotification object:UIApplication.sharedApplication];
    return @{@"dispatched": @YES};
}
