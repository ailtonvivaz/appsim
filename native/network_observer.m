#import "network_observer.h"
#import "network_flows.h"
#import <objc/runtime.h>
#import <os/lock.h>
#include <time.h>

// One record per observed data task, owned by the task. Neither a session
// nor a task is retained by the observer. No queue, polling or delegate shim.
static char observationKey;
static os_unfair_lock totalsLock = OS_UNFAIR_LOCK_INIT;
static struct TrafficTotals {
    BOOL available;
    uint64_t active, completed, failed, responses, httpErrors, received, sent, elapsed;
} totals;

static uint64_t traffic_now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

@interface AppsimDataObservation : NSObject {
    uint64_t _start;
    BOOL _active;
}
- (void)observe:(NSURLSessionTask *)task;
@end

@implementation AppsimDataObservation

- (void)abandon {
    os_unfair_lock_lock(&totalsLock);
    if (_active) totals.active--;
    _active = NO;
    os_unfair_lock_unlock(&totalsLock);
}

- (void)dealloc {
    // A task discarded without a terminal notification has no known result.
    [self abandon];
}

- (void)observe:(NSURLSessionTask *)task {
    _start = traffic_now();
    appsim_network_start(task, _start);
    os_unfair_lock_lock(&totalsLock);
    totals.active++;
    _active = YES;
    os_unfair_lock_unlock(&totalsLock);
    @try {
        [task addObserver:self forKeyPath:@"state"
            options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial
            context:&observationKey];
    } @catch (NSException *exception) {
        [self abandon];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (context != &observationKey) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    @try {
        NSNumber *state = change[NSKeyValueChangeNewKey];
        if (![state isKindOfClass:NSNumber.class] ||
            state.integerValue != NSURLSessionTaskStateCompleted) return;
        NSURLSessionTask *task = object;
        uint64_t elapsed = traffic_now() - _start;
        BOOL failed = task.error != nil;
        NSURLResponse *response = task.response;
        BOOL http = [response isKindOfClass:NSHTTPURLResponse.class];
        BOOL httpError = http && [(NSHTTPURLResponse *)response statusCode] >= 400;
        int64_t received = task.countOfBytesReceived, sent = task.countOfBytesSent;
        os_unfair_lock_lock(&totalsLock);
        BOOL completed = _active;
        if (completed) {
            _active = NO;
            totals.active--;
            totals.completed++;
            totals.failed += failed;
            totals.responses += http;
            totals.httpErrors += httpError;
            totals.received += MAX(received, 0);
            totals.sent += MAX(sent, 0);
            totals.elapsed += elapsed;
        }
        os_unfair_lock_unlock(&totalsLock);
        [task removeObserver:self forKeyPath:@"state" context:&observationKey];
        if (completed) appsim_network_finish(task, _start);
    } @catch (NSException *exception) {
        // Never propagate observation errors onto the task's callback path.
        [self abandon];
    }
}
@end

static void observe_data_task(NSURLSessionTask *task) {
    if (![task isKindOfClass:NSURLSessionDataTask.class] ||
        [task isKindOfClass:NSURLSessionUploadTask.class] ||
        task.state != NSURLSessionTaskStateSuspended) return;
    AppsimDataObservation *record;
    // Multiple resume calls, including after a suspend, count as one task.
    // Do not acquire the task's lock or call Foundation under this guard.
    @synchronized (AppsimDataObservation.class) {
        if (objc_getAssociatedObject(task, &observationKey)) return;
        record = [AppsimDataObservation new];
        objc_setAssociatedObject(task, &observationKey, record, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [record observe:task];
}

void appsim_traffic_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Only the public base implementation. Subclasses that bypass it,
        // background transfers and other networking stacks may be missing.
        SEL resume = @selector(resume);
        Method method = class_getInstanceMethod(NSURLSessionTask.class, resume);
        if (!method) return;
        IMP original = method_getImplementation(method);
        if (!original) return;
        IMP wrapper = imp_implementationWithBlock(^(NSURLSessionTask *task) {
            @try {
                observe_data_task(task);
            } @catch (NSException *exception) {
                // A failed observation must never suppress or retry resume.
            }
            ((void (*)(id,SEL))original)(task, resume);
        });
        if (!wrapper) return;
        method_setImplementation(method, wrapper);
        os_unfair_lock_lock(&totalsLock);
        totals.available = YES;
        os_unfair_lock_unlock(&totalsLock);
    });
}

NSDictionary *appsim_traffic(void) {
    os_unfair_lock_lock(&totalsLock);
    struct TrafficTotals t = totals;
    os_unfair_lock_unlock(&totalsLock);
    return @{
        @"partial":@YES, @"available":@(t.available),
        @"started":@(t.completed + t.active), @"in_flight":@(t.active),
        @"completed":@(t.completed), @"failed":@(t.failed),
        @"http_responses":@(t.responses), @"http_errors":@(t.httpErrors),
        @"bytes_received":@(t.received), @"bytes_sent":@(t.sent),
        @"duration_ms":@(t.elapsed / NSEC_PER_MSEC)
    };
}
