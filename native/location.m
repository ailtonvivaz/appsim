#import "location.h"
#import "permission_requests.h"
#import "permission_store.h"
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>

// Getters may run on background queues. Keep the service switch and the
// cached fix together. Manager bookkeeping and delivery use the main queue.
static BOOL servicesEnabled = YES;
static CLLocation *lastFix;
static BOOL askedForUpgrade;

@interface AppsimLocationSubscription : NSObject
@property(nonatomic, weak) id<CLLocationManagerDelegate> delegate;
@property(nonatomic) CLAuthorizationStatus status;
@property(nonatomic) BOOL reduced;
@property(nonatomic) BOOL notified;
@property(nonatomic) BOOL watching;
@property(nonatomic) BOOL pending;
@end

@implementation AppsimLocationSubscription
@end

static NSMapTable<CLLocationManager *, AppsimLocationSubscription *> *subscriptions;

static AppsimLocationSubscription *subscription(CLLocationManager *manager) {
    AppsimLocationSubscription *state = [subscriptions objectForKey:manager];
    if (!state) {
        state = [AppsimLocationSubscription new];
        [subscriptions setObject:state forKey:manager];
    }
    return state;
}

BOOL appsim_location_services_enabled(void) {
    @synchronized(AppsimLocationSubscription.class) { return servicesEnabled; }
}

static NSString *setting(void) {
    // Core Location reports effective denial while services are disabled.
    // The protocol still reports the app's saved permission independently.
    return appsim_location_services_enabled() ? appsim_permissions_current()[@"location"] : @"denied";
}

static CLAuthorizationStatus status(NSString *value) {
    if ([value isEqual:@"always"]) return kCLAuthorizationStatusAuthorizedAlways;
    if ([value isEqual:@"denied"]) return kCLAuthorizationStatusDenied;
    if ([value isEqual:@"granted"] || [value isEqual:@"once"] ||
        [value isEqual:@"granted_approximate"]) return kCLAuthorizationStatusAuthorizedWhenInUse;
    return kCLAuthorizationStatusNotDetermined;
}

static BOOL allowed(CLAuthorizationStatus value) {
    return value == kCLAuthorizationStatusAuthorizedAlways ||
           value == kCLAuthorizationStatusAuthorizedWhenInUse;
}

static CLLocation *fix(NSString *value) {
    if (!allowed(status(value))) return nil;
    CLLocation *location;
    @synchronized(AppsimLocationSubscription.class) { location = servicesEnabled ? lastFix : nil; }
    if (!location || ![value isEqual:@"granted_approximate"]) return location;
    const double grid = .05;
    CLLocationCoordinate2D point = location.coordinate;
    point.latitude = round(point.latitude / grid) * grid;
    point.longitude = round(point.longitude / grid) * grid;
    return [[CLLocation alloc] initWithCoordinate:point altitude:0 horizontalAccuracy:5000
                                verticalAccuracy:-1 timestamp:location.timestamp];
}

static void denied(CLLocationManager *manager) {
    id<CLLocationManagerDelegate> delegate = manager.delegate;
    if ([delegate respondsToSelector:@selector(locationManager:didFailWithError:)])
        [delegate locationManager:manager didFailWithError:
            [NSError errorWithDomain:kCLErrorDomain code:kCLErrorDenied userInfo:nil]];
}

static void deliver(CLLocationManager *manager, CLLocation *location) {
    id<CLLocationManagerDelegate> delegate = manager.delegate;
    if ([delegate respondsToSelector:@selector(locationManager:didUpdateLocations:)])
        [delegate locationManager:manager didUpdateLocations:@[location]];
}

static void notify(CLLocationManager *manager, NSString *value) {
    AppsimLocationSubscription *state = subscription(manager);
    id<CLLocationManagerDelegate> delegate = manager.delegate;
    CLAuthorizationStatus next = status(value);
    BOOL reduced = [value isEqual:@"granted_approximate"];
    BOOL first = !state.notified || delegate != state.delegate;
    if (!first && state.status == next && state.reduced == reduced) return;

    // Update before invoking client code. A request, a sheet answer and a
    // permission command can all observe the same transition.
    BOOL lost = allowed(state.status) && !allowed(next);
    state.delegate = delegate;
    state.notified = delegate != nil;
    state.status = next;
    state.reduced = reduced;
    if ([delegate respondsToSelector:@selector(locationManagerDidChangeAuthorization:)])
        [delegate locationManagerDidChangeAuthorization:manager];
    else if ([delegate respondsToSelector:@selector(locationManager:didChangeAuthorizationStatus:)])
        [delegate locationManager:manager didChangeAuthorizationStatus:next];
    if (!allowed(next) && (state.pending || (state.watching && lost))) {
        state.pending = NO;
        denied(manager);
    }
}

void appsim_location_changed(void) {
    NSString *current = setting();
    if ([appsim_permissions_current()[@"location"] isEqual:@"undetermined"]) askedForUpgrade = NO;
    for (CLLocationManager *manager in subscriptions.keyEnumerator.allObjects)
        notify(manager, current);
}

BOOL appsim_location_enable(BOOL enabled) {
    // A visible or queued prompt must receive an explicit decision. Do not
    // silently grant, deny or dismiss it as a side effect of this switch.
    if (!enabled && [appsim_pending_permissions() containsObject:@"location"]) return NO;
    @synchronized(AppsimLocationSubscription.class) {
        if (servicesEnabled == enabled) return YES;
        servicesEnabled = enabled;
        lastFix = nil;
    }
    // Effective denial completes pending requests once. Active watches keep
    // their subscription and can resume only on a fresh, authorized fix.
    appsim_location_changed();
    return YES;
}

BOOL appsim_location_set(double latitude, double longitude) {
    CLLocation *location = [[CLLocation alloc] initWithCoordinate:CLLocationCoordinate2DMake(latitude, longitude)
        altitude:760 horizontalAccuracy:5 verticalAccuracy:5 timestamp:NSDate.date];
    @synchronized(AppsimLocationSubscription.class) {
        if (!servicesEnabled) return NO;
        lastFix = location;
    }
    CLLocation *current = fix(setting());
    if (!current) return YES;
    for (CLLocationManager *manager in subscriptions.keyEnumerator.allObjects) {
        AppsimLocationSubscription *state = [subscriptions objectForKey:manager];
        if (state.pending || state.watching) {
            state.pending = NO;
            deliver(manager, current);
        }
    }
    return YES;
}

static void request(BOOL always) {
    // An off-service request must not become a prompt if the caller's queue
    // races an enable command before the main thread handles it.
    if (!appsim_location_services_enabled()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        CLAuthorizationStatus current = status(setting());
        BOOL upgrade = always && current == kCLAuthorizationStatusAuthorizedWhenInUse;
        if (!upgrade && current != kCLAuthorizationStatusNotDetermined) return;
        if (upgrade && askedForUpgrade) return;
        NSString *kind = upgrade ? @"upgrade" : (always ? @"always" : nil);
        if (!ask_reason(@"location", kind)) return;
        if (upgrade) askedForUpgrade = YES;
        appsim_request_permission(@"location", kind, ^{});
    });
}

static void begin(CLLocationManager *manager, BOOL continuous) {
    dispatch_async(dispatch_get_main_queue(), ^{
        AppsimLocationSubscription *state = subscription(manager);
        if (state.watching) return;
        state.watching = continuous;
        NSString *current = setting();
        CLLocation *location = fix(current);
        state.pending = !continuous && !location && allowed(status(current));
        if (location) deliver(manager, location);
        else if (!allowed(status(current))) denied(manager);
    });
}

void appsim_location_install(AppsimLocationHook hook) {
    // Installing again on image load must not capture a replacement setter.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        subscriptions = [NSMapTable weakToStrongObjectsMapTable];
        NSString *type = @"CLLocationManager";
        Method method = class_getInstanceMethod(CLLocationManager.class, @selector(setDelegate:));
        void (*original)(id, SEL, id) = (void *)method_getImplementation(method);
        hook(type, @"setDelegate:", NO, ^(CLLocationManager *manager, id delegate) {
            original(manager, @selector(setDelegate:), delegate);
            dispatch_async(dispatch_get_main_queue(), ^{ notify(manager, setting()); });
        });
        hook(type, @"authorizationStatus", YES, ^CLAuthorizationStatus(id receiver) {
            return status(setting());
        });
        hook(type, @"authorizationStatus", NO, ^CLAuthorizationStatus(id receiver) {
            return status(setting());
        });
        hook(type, @"accuracyAuthorization", NO, ^CLAccuracyAuthorization(id receiver) {
            return [setting() isEqual:@"granted_approximate"] ?
                CLAccuracyAuthorizationReducedAccuracy : CLAccuracyAuthorizationFullAccuracy;
        });
        hook(type, @"locationServicesEnabled", YES, ^BOOL(id receiver) {
            return appsim_location_services_enabled();
        });
        hook(type, @"requestWhenInUseAuthorization", NO, ^(id receiver) { request(NO); });
        hook(type, @"requestAlwaysAuthorization", NO, ^(id receiver) { request(YES); });
        hook(type, @"requestLocation", NO, ^(CLLocationManager *manager) { begin(manager, NO); });
        hook(type, @"startUpdatingLocation", NO, ^(CLLocationManager *manager) { begin(manager, YES); });
        hook(type, @"stopUpdatingLocation", NO, ^(CLLocationManager *manager) {
            dispatch_async(dispatch_get_main_queue(), ^{
                AppsimLocationSubscription *state = [subscriptions objectForKey:manager];
                state.pending = state.watching = NO;
            });
        });
        hook(type, @"location", NO, ^CLLocation *(id receiver) { return fix(setting()); });
    });
}
