#import "diagnostics.h"
#import <QuartzCore/CADisplayLink.h>
#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import <os/lock.h>
#include <sys/resource.h>
#include <time.h>

enum {
    Capacity = 256, PageSize = 64, RetentionMS = 60000,
    FrameCapacity = 256, WindowMS = 1000, ProbeMS = 100, StallMS = 500
};
enum { Debug, Info, Warning, Error, Fault, LevelCount };
enum {
    Installed, MainReady, BecameActive, EnteredBackground, MemoryWarning, MainStalled, MainRecovered,
    Ready, Action, NetworkStarted, NetworkCompleted, NetworkRetry, NetworkFailed, StorageRead,
    StorageWrite, ValidationFailed, RenderCompleted, OperationCancelled, Failure, EventCount
};
static NSString *const levels[LevelCount] = { @"debug", @"info", @"warning", @"error", @"fault" };
static NSString *const events[EventCount] = {
    @"installed", @"main_ready", @"became_active", @"entered_background", @"memory_warning",
    @"main_stalled", @"main_recovered", @"ready", @"action", @"network_started",
    @"network_completed", @"network_retry", @"network_failed", @"storage_read", @"storage_write",
    @"validation_failed", @"render_completed", @"operation_cancelled", @"failure"
};

typedef struct {
    uint64_t id, elapsed;
    uint8_t event, level;
} Entry;

typedef struct {
    uint64_t start, newest, overwritten, expired;
    size_t count;
    Entry entries[Capacity];
    uint64_t frames, ticks[FrameCapacity];
    uint64_t pendingSince, lastDelay, stalls, longest;
    bool pending, ready, stalled;
} Diagnostics;
_Static_assert(sizeof(Diagnostics) < 16 * 1024, "diagnostic buffer budget");

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static Diagnostics *state;
static dispatch_source_t timer;

// This clock excludes host sleep and is independent of simulated wall time.
static uint64_t nowMS(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / NSEC_PER_MSEC;
}

// All ring operations use the same lock. Never invoke the app or build
// Objective-C objects while holding it.
static void expire(uint64_t elapsed) {
    while (state->count) {
        Entry *entry = &state->entries[(state->newest - state->count) % Capacity];
        if (elapsed - entry->elapsed < RetentionMS) break;
        *entry = (Entry){0};
        state->count--;
        state->expired++;
    }
}

static void record(uint64_t elapsed, uint8_t event, uint8_t level) {
    expire(elapsed);
    if (state->count == Capacity) state->overwritten++;
    else state->count++;
    uint64_t id = ++state->newest;
    state->entries[(id - 1) % Capacity] = (Entry){ id, elapsed, event, level };
}

static void emit(uint8_t event, uint8_t level) {
    os_unfair_lock_lock(&lock);
    record(nowMS() - state->start, event, level);
    os_unfair_lock_unlock(&lock);
}

static int token(id value, NSString *const *list, int first, int count) {
    if (![value isKindOfClass:NSString.class] || [value length] > 32) return -1;
    for (int i = first; i < count; i++) {
        if ([list[i] isEqualToString:value]) return i;
    }
    return -1;
}

static void applicationEvent(NSNotification *note) {
    NSDictionary *fields = note.userInfo;
    if (note.object || ![fields isKindOfClass:NSDictionary.class] || fields.count != 2) return;
    int event = token(fields[@"event"], events, Ready, EventCount);
    int level = token(fields[@"level"], levels, 0, LevelCount);
    if (event >= 0 && level >= 0) emit(event, level);
}

static void updateStall(uint64_t elapsed) {
    if (!state->pending) return;
    uint64_t delay = elapsed - state->pendingSince;
    if (delay < StallMS) return;
    if (!state->stalled) {
        state->stalled = true;
        state->stalls++;
        record(elapsed, MainStalled, Warning);
    }
    if (delay > state->longest) state->longest = delay;
}

static void acknowledge(void) {
    os_unfair_lock_lock(&lock);
    uint64_t elapsed = nowMS() - state->start;
    // Count the stall even if both queues were starved and the acknowledgement
    // won the race with the next timer tick.
    updateStall(elapsed);
    state->lastDelay = elapsed - state->pendingSince;
    if (state->stalled) record(elapsed, MainRecovered, Info);
    if (!state->ready) record(elapsed, MainReady, Info);
    state->ready = true;
    state->pending = state->stalled = false;
    os_unfair_lock_unlock(&lock);
}

// At most one pending block, even when the main thread never recovers.
static void probe(void) {
    os_unfair_lock_lock(&lock);
    uint64_t elapsed = nowMS() - state->start;
    expire(elapsed);
    updateStall(elapsed);
    bool send = !state->pending;
    if (send) {
        state->pendingSince = elapsed;
        state->pending = true;
    }
    os_unfair_lock_unlock(&lock);
    if (send) dispatch_async(dispatch_get_main_queue(), ^{ acknowledge(); });
}

@interface AppsimDiagnosticsClock : NSObject
@end

@implementation AppsimDiagnosticsClock
- (void)tick:(CADisplayLink *)link {
    os_unfair_lock_lock(&lock);
    state->ticks[state->frames++ % FrameCapacity] = nowMS() - state->start;
    os_unfair_lock_unlock(&lock);
}
@end

BOOL appsim_diagnostics_install(void) {
    if (state) return NO;
    state = calloc(1, sizeof(*state));
    if (!state) return NO;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                   dispatch_queue_create("appsim.diagnostics", DISPATCH_QUEUE_SERIAL));
    if (!timer) {
        free(state);
        state = NULL;
        return NO;
    }
    state->start = nowMS();
    emit(Installed, Info);
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:@"AppsimDiagnosticEvent" object:nil queue:nil
                    usingBlock:^(NSNotification *note) { applicationEvent(note); }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { emit(BecameActive, Info); }];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { emit(EnteredBackground, Info); }];
    [center addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { emit(MemoryWarning, Warning); }];
    dispatch_async(dispatch_get_main_queue(), ^{
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:[AppsimDiagnosticsClock new]
                                                         selector:@selector(tick:)];
        [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    });
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, ProbeMS * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{ probe(); });
    dispatch_resume(timer);
    return YES;
}

static uint64_t microseconds(struct timeval tv) {
    return (uint64_t)tv.tv_sec * 1000000 + tv.tv_usec;
}

static NSDictionary *sample(void) {
    struct rusage cpu = {0};
    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (getrusage(RUSAGE_SELF, &cpu) != 0 ||
        task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) return @{ @"error": @"unsupported" };

    os_unfair_lock_lock(&lock);
    uint64_t elapsed = nowMS() - state->start;
    updateStall(elapsed);
    uint64_t delay = state->pending ? elapsed - state->pendingSince : state->lastDelay;
    uint64_t stalls = state->stalls, longest = state->longest;
    bool ready = state->ready, stalled = state->stalled;
    uint64_t frames = state->frames, window = MIN(WindowMS, elapsed), ticks = 0;
    while (ticks < frames && ticks < FrameCapacity &&
           state->ticks[(frames - 1 - ticks) % FrameCapacity] > elapsed - window) ticks++;
    os_unfair_lock_unlock(&lock);

    return @{
        @"elapsed_ms": @(elapsed), @"cpu_user_us": @(microseconds(cpu.ru_utime)),
        @"cpu_system_us": @(microseconds(cpu.ru_stime)), @"resident_bytes": @(vm.resident_size),
        @"footprint_bytes": @(vm.phys_footprint), @"frame_source": @"display_link",
        @"frame_ticks": @(frames), @"frame_window_ms": @(window), @"frame_window_ticks": @(ticks),
        @"main_state": stalled ? @"stalled" : (ready ? @"responsive" : @"starting"),
        @"main_delay_ms": @(delay), @"stalls": @(stalls), @"longest_stall_ms": @(longest)
    };
}

static NSDictionary *logs(NSDictionary *request) {
    NSNumber *cursor = request[@"after"] ?: @0, *size = request[@"limit"] ?: @(PageSize);
    int minimum = token(request[@"level"] ?: @"debug", levels, 0, LevelCount);
    if (minimum < 0 || ![cursor isKindOfClass:NSNumber.class] || ![size isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)cursor) == CFBooleanGetTypeID() ||
        CFGetTypeID((__bridge CFTypeRef)size) == CFBooleanGetTypeID() ||
        [cursor compare:@0] == NSOrderedAscending || ![cursor isEqualToNumber:@(cursor.unsignedLongLongValue)] ||
        size.unsignedLongLongValue < 1 || size.unsignedLongLongValue > PageSize ||
        ![size isEqualToNumber:@(size.unsignedLongLongValue)]) return @{ @"error": @"invalid_request" };
    uint64_t after = cursor.unsignedLongLongValue, limit = size.unsignedLongLongValue;
    Entry page[PageSize];
    size_t count = 0;
    bool more = false;
    os_unfair_lock_lock(&lock);
    expire(nowMS() - state->start);
    uint64_t newest = state->newest, oldest = state->count ? newest - state->count + 1 : 0;
    uint64_t expired = state->expired, overwritten = state->overwritten;
    for (size_t i = 0; i < state->count; i++) {
        Entry entry = state->entries[(oldest - 1 + i) % Capacity];
        if (entry.id <= after || entry.level < minimum) continue;
        if (count == limit) {
            more = true;
            break;
        }
        page[count++] = entry;
    }
    os_unfair_lock_unlock(&lock);

    uint64_t next = more ? page[count - 1].id : MAX(after, newest);
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; i++) {
        Entry e = page[i];
        [entries addObject:@{
            @"id": @(e.id), @"elapsed_ms": @(e.elapsed),
            @"source": e.event < Ready ? @"agent" : @"app",
            @"event": events[e.event], @"level": levels[e.level]
        }];
    }
    return @{
        @"oldest": @(oldest), @"newest": @(newest), @"next": @(next), @"more": @(more),
        @"partial": @YES, @"expired": @(expired), @"overwritten": @(overwritten),
        @"level": levels[minimum], @"entries": entries
    };
}

NSDictionary *appsim_diagnostics_command(NSDictionary *request) {
    BOOL metrics = [request[@"cmd"] isEqual:@"diagnostics"];
    if (!metrics && ![request[@"cmd"] isEqual:@"diagnostic_logs"]) return nil;
    if (!state) return @{ @"error": @"unsupported" };
    return metrics ? sample() : logs(request);
}
