#import "motion.h"
#import "permission_requests.h"
#import "permission_store.h"
#import "window_access.h"
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#include <math.h>

// Samples are immutable after publication. A paired update shares a single
// boot-relative timestamp, including when read from a different manager.
@interface AppsimAcceleration : CMAccelerometerData
@property(nonatomic) CMAcceleration axes;
@property(nonatomic) NSTimeInterval time;
@end

@implementation AppsimAcceleration
+ (BOOL)supportsSecureCoding { return YES; }
- (CMAcceleration)acceleration { return _axes; }
- (NSTimeInterval)timestamp { return _time; }
- (id)copyWithZone:(NSZone *)zone { return self; }
- (NSString *)description {
    return [NSString stringWithFormat:@"<CMAccelerometerData x=%g y=%g z=%g timestamp=%f>",
            _axes.x, _axes.y, _axes.z, _time];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        _axes = (CMAcceleration){[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"],
                                 [coder decodeDoubleForKey:@"z"]};
        _time = [coder decodeDoubleForKey:@"timestamp"];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_axes.x forKey:@"x"];
    [coder encodeDouble:_axes.y forKey:@"y"];
    [coder encodeDouble:_axes.z forKey:@"z"];
    [coder encodeDouble:_time forKey:@"timestamp"];
}
@end

@interface AppsimRotation : CMGyroData
@property(nonatomic) CMRotationRate axes;
@property(nonatomic) NSTimeInterval time;
@end

@implementation AppsimRotation
+ (BOOL)supportsSecureCoding { return YES; }
- (CMRotationRate)rotationRate { return _axes; }
- (NSTimeInterval)timestamp { return _time; }
- (id)copyWithZone:(NSZone *)zone { return self; }
- (NSString *)description {
    return [NSString stringWithFormat:@"<CMGyroData x=%g y=%g z=%g timestamp=%f>",
            _axes.x, _axes.y, _axes.z, _time];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        _axes = (CMRotationRate){[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"],
                                 [coder decodeDoubleForKey:@"z"]};
        _time = [coder decodeDoubleForKey:@"timestamp"];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_axes.x forKey:@"x"];
    [coder encodeDouble:_axes.y forKey:@"y"];
    [coder encodeDouble:_axes.z forKey:@"z"];
    [coder encodeDouble:_time forKey:@"timestamp"];
}
@end

typedef NS_ENUM(NSUInteger, Sensor) { Acceleration, Rotation };
typedef void (^MotionHandler)(id, NSError *);

// The manager owns one subscription per sensor. The registry and queued
// operations reference them weakly so releasing a manager stops delivery.
@interface AppsimMotionSubscription : NSObject
@property(nonatomic) Sensor sensor;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, copy) MotionHandler handler;
@property(nonatomic, strong) CMLogItem *pending;
@property(nonatomic, weak) NSBlockOperation *operation;
- (void)offer:(CMLogItem *)sample;
@end

static NSHashTable<AppsimMotionSubscription *> *subscriptions;
static CMLogItem *latest[2];
static uint64_t shakes;

static BOOL granted(void) {
    return [appsim_permissions_current()[@"motion"] isEqual:@"granted"];
}

@implementation AppsimMotionSubscription
// Called under the registry lock. A suspended application queue retains at
// most one operation and the most recent undelivered value for this stream.
- (void)offer:(CMLogItem *)sample {
    if (!sample || !_handler) return;
    _pending = sample;
    if (_operation) return;
    __weak typeof(self) weakSelf = self;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        MotionHandler callback;
        CMLogItem *value;
        @synchronized (subscriptions) {
            AppsimMotionSubscription *stream = weakSelf;
            if (!stream.pending || !granted()) return;
            callback = stream.handler;
            value = stream.pending;
            stream.pending = nil;
        }
        // Never run application handlers inside the registry or grant lock.
        if (callback) callback(value, nil);
    }];
    __weak NSBlockOperation *weakOp = op;
    op.completionBlock = ^{
        @synchronized (subscriptions) {
            AppsimMotionSubscription *stream = weakSelf;
            if (!stream || stream.operation != weakOp) return;
            stream.operation = nil;
            if (weakOp.cancelled) stream.pending = nil;
            else [stream offer:stream.pending];
        }
    };
    _operation = op;
    [_queue addOperation:op];
}
@end

static void revokeMotion(void) {
    @synchronized (subscriptions) {
        latest[Acceleration] = latest[Rotation] = nil;
        for (AppsimMotionSubscription *stream in subscriptions) stream.pending = nil;
    }
}

static void stop(id manager, Sensor sensor) {
    @synchronized (subscriptions) {
        AppsimMotionSubscription *stream = objc_getAssociatedObject(manager, &latest[sensor]);
        if (!stream) return;
        [subscriptions removeObject:stream];
        stream.pending = nil;
        stream.handler = nil;
        objc_setAssociatedObject(manager, &latest[sensor], nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void start(id manager, Sensor sensor, NSOperationQueue *queue, MotionHandler handler) {
    AppsimMotionSubscription *stream = [AppsimMotionSubscription new];
    stream.sensor = sensor;
    stream.queue = queue;
    stream.handler = handler;
    @synchronized (subscriptions) {
        stop(manager, sensor);
        objc_setAssociatedObject(manager, &latest[sensor], stream, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [subscriptions addObject:stream];
        if (granted()) [stream offer:latest[sensor]];
    }
    if ([appsim_permissions_current()[@"motion"] isEqual:@"undetermined"] && ask_reason(@"motion", nil))
        appsim_request_permission(@"motion", nil, ^{});
}

static BOOL active(id manager, Sensor sensor) {
    @synchronized (subscriptions) {
        return granted() && objc_getAssociatedObject(manager, &latest[sensor]) != nil;
    }
}

static id polling(id manager, Sensor sensor) {
    @synchronized (subscriptions) {
        return active(manager, sensor) ? latest[sensor] : nil;
    }
}

// Intervals round-trip as app preferences. Only a driver publication
// advances sample time, so no background sensor timer is started.
static char intervals[2];
static void setInterval(id manager, Sensor sensor, NSTimeInterval value) {
    if (isfinite(value) && value > 0)
        objc_setAssociatedObject(manager, &intervals[sensor], @(value), OBJC_ASSOCIATION_RETAIN);
}

static NSTimeInterval interval(id manager, Sensor sensor) {
    NSNumber *value = objc_getAssociatedObject(manager, &intervals[sensor]);
    return value ? value.doubleValue : 0.01;
}

// Install these implementations on the public manager itself. This also
// covers application subclasses that invoke their superclass. Keep other
// CMMotionManager streams unavailable, including reference-frame variants.
@interface AppsimMotionMethods : NSObject
@end

@implementation AppsimMotionMethods
+ (NSInteger)authorizationStatus {
    NSString *value = appsim_permissions_current()[@"motion"];
    if ([value isEqual:@"granted"]) return CMAuthorizationStatusAuthorized;
    if ([value isEqual:@"denied"]) return CMAuthorizationStatusDenied;
    return CMAuthorizationStatusNotDetermined;
}
- (BOOL)isAccelerometerAvailable { return YES; }
- (BOOL)isAccelerometerActive { return active(self, Acceleration); }
- (NSTimeInterval)accelerometerUpdateInterval { return interval(self, Acceleration); }
- (void)setAccelerometerUpdateInterval:(NSTimeInterval)value { setInterval(self, Acceleration, value); }
- (CMAccelerometerData *)accelerometerData { return polling(self, Acceleration); }
- (void)startAccelerometerUpdates { start(self, Acceleration, nil, nil); }
- (void)startAccelerometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMAccelerometerHandler)handler {
    if (queue && handler) start(self, Acceleration, queue, (MotionHandler)handler);
}
- (void)stopAccelerometerUpdates { stop(self, Acceleration); }
- (BOOL)isGyroAvailable { return YES; }
- (BOOL)isGyroActive { return active(self, Rotation); }
- (NSTimeInterval)gyroUpdateInterval { return interval(self, Rotation); }
- (void)setGyroUpdateInterval:(NSTimeInterval)value { setInterval(self, Rotation, value); }
- (CMGyroData *)gyroData { return polling(self, Rotation); }
- (void)startGyroUpdates { start(self, Rotation, nil, nil); }
- (void)startGyroUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMGyroHandler)handler {
    if (queue && handler) start(self, Rotation, queue, (MotionHandler)handler);
}
- (void)stopGyroUpdates { stop(self, Rotation); }
+ (CMAttitudeReferenceFrame)availableAttitudeReferenceFrames { return 0; }
- (CMAttitudeReferenceFrame)attitudeReferenceFrame { return 0; }
- (BOOL)showsDeviceMovementDisplay { return NO; }
- (void)setShowsDeviceMovementDisplay:(BOOL)show {}
- (id)deviceMotionBody { return nil; }
- (void)setDeviceMotionBody:(id)body {}
- (BOOL)isDeviceMotionAvailable { return NO; }
- (BOOL)isDeviceMotionActive { return NO; }
- (NSTimeInterval)deviceMotionUpdateInterval { return 0; }
- (void)setDeviceMotionUpdateInterval:(NSTimeInterval)value {}
- (CMDeviceMotion *)deviceMotion { return nil; }
- (void)startDeviceMotionUpdates {}
- (void)startDeviceMotionUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMDeviceMotionHandler)handler {}
- (void)startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)frame {}
- (void)startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)frame
                                           toQueue:(NSOperationQueue *)queue withHandler:(CMDeviceMotionHandler)handler {}
- (void)stopDeviceMotionUpdates {}
- (BOOL)isMagnetometerAvailable { return NO; }
- (BOOL)isMagnetometerActive { return NO; }
- (NSTimeInterval)magnetometerUpdateInterval { return 0; }
- (void)setMagnetometerUpdateInterval:(NSTimeInterval)value {}
- (CMMagnetometerData *)magnetometerData { return nil; }
- (void)startMagnetometerUpdates {}
- (void)startMagnetometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMMagnetometerHandler)handler {}
- (void)stopMagnetometerUpdates {}
@end

static BOOL compatible(char a, char b) {
    return a == b || ((a == 'c' || a == 'B') && (b == 'c' || b == 'B'))
        || ((a == 'q' || a == 'Q') && (b == 'q' || b == 'Q'));
}

static BOOL replace(Class type, Class source, SEL selector, BOOL required) {
    Method actual = class_getInstanceMethod(type, selector);
    if (!actual) return !required;
    Method replacement = class_getInstanceMethod(source, selector);
    if (!replacement || method_getNumberOfArguments(actual) != method_getNumberOfArguments(replacement))
        return NO;
    char left[64], right[64];
    method_getReturnType(actual, left, sizeof(left));
    method_getReturnType(replacement, right, sizeof(right));
    if (!compatible(left[0], right[0])) return NO;
    for (unsigned i = 2; i < method_getNumberOfArguments(actual); ++i) {
        method_getArgumentType(actual, i, left, sizeof(left));
        method_getArgumentType(replacement, i, right, sizeof(right));
        if (!compatible(left[0], right[0])) return NO;
    }
    IMP imp = method_getImplementation(replacement);
    class_replaceMethod(type, selector, imp, method_getTypeEncoding(actual));
    return class_getMethodImplementation(type, selector) == imp;
}

static BOOL install(void) {
    Class manager = CMMotionManager.class, source = AppsimMotionMethods.class;
    subscriptions = [NSHashTable weakObjectsHashTable];
    if (!manager || !subscriptions) return NO;
    // Core Motion can contact its service when a manager is initialized,
    // before any subscription. The synthetic manager needs only NSObject's
    // lifetime and associated objects. No native manager internals exist.
    SEL plain[] = {@selector(init), NSSelectorFromString(@"dealloc"),
                   @selector(description), @selector(debugDescription), @selector(hash), @selector(isEqual:)};
    for (size_t i = 0; i < sizeof(plain) / sizeof(*plain); ++i)
        if (!replace(manager, NSObject.class, plain[i], YES)) return NO;
    SEL required[] = {
        @selector(isAccelerometerAvailable), @selector(isAccelerometerActive), @selector(accelerometerData),
        @selector(accelerometerUpdateInterval), @selector(setAccelerometerUpdateInterval:),
        @selector(startAccelerometerUpdates), @selector(startAccelerometerUpdatesToQueue:withHandler:),
        @selector(stopAccelerometerUpdates), @selector(isGyroAvailable), @selector(isGyroActive),
        @selector(gyroUpdateInterval), @selector(setGyroUpdateInterval:),
        @selector(gyroData), @selector(startGyroUpdates), @selector(startGyroUpdatesToQueue:withHandler:),
        @selector(stopGyroUpdates),
    };
    for (size_t i = 0; i < sizeof(required) / sizeof(*required); ++i)
        if (!replace(manager, source, required[i], YES)) return NO;
    SEL optional[] = {
        @selector(attitudeReferenceFrame), @selector(showsDeviceMovementDisplay),
        @selector(setShowsDeviceMovementDisplay:), @selector(deviceMotionBody), @selector(setDeviceMotionBody:),
        @selector(deviceMotionUpdateInterval), @selector(setDeviceMotionUpdateInterval:),
        @selector(isDeviceMotionAvailable), @selector(isDeviceMotionActive), @selector(deviceMotion),
        @selector(startDeviceMotionUpdates), @selector(startDeviceMotionUpdatesToQueue:withHandler:),
        @selector(startDeviceMotionUpdatesUsingReferenceFrame:),
        @selector(startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:), @selector(stopDeviceMotionUpdates),
        @selector(isMagnetometerAvailable), @selector(isMagnetometerActive), @selector(magnetometerData),
        @selector(magnetometerUpdateInterval), @selector(setMagnetometerUpdateInterval:),
        @selector(startMagnetometerUpdates), @selector(startMagnetometerUpdatesToQueue:withHandler:),
        @selector(stopMagnetometerUpdates),
    };
    for (size_t i = 0; i < sizeof(optional) / sizeof(*optional); ++i)
        if (!replace(manager, source, optional[i], NO)) return NO;
    if (!replace(object_getClass(manager), object_getClass(source), @selector(authorizationStatus), NO) ||
        !replace(object_getClass(manager), object_getClass(source), @selector(availableAttitudeReferenceFrames), NO))
        return NO;
    appsim_motion_on_revoke(revokeMotion);
    return YES;
}

static BOOL installed;
BOOL appsim_motion_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ installed = install(); });
    return installed;
}

static NSDictionary *report(void) {
    @synchronized (subscriptions) {
        NSString *permission = appsim_permissions_current()[@"motion"];
        BOOL allowed = [permission isEqual:@"granted"];
        BOOL running[2] = { NO, NO };
        if (allowed) {
            for (AppsimMotionSubscription *stream in subscriptions) running[stream.sensor] = YES;
        }
        CMAccelerometerData *accel = allowed ? (id)latest[Acceleration] : nil;
        CMGyroData *gyro = allowed ? (id)latest[Rotation] : nil;
        CMAcceleration a = accel.acceleration;
        CMRotationRate r = gyro.rotationRate;
        return @{@"permission":permission, @"shakes":@(shakes),
                 @"accelerometer_active":@(running[Acceleration]), @"gyro_active":@(running[Rotation]),
                 @"acceleration":accel ? @[@(a.x), @(a.y), @(a.z)] : NSNull.null,
                 @"rotation_rate":gyro ? @[@(r.x), @(r.y), @(r.z)] : NSNull.null};
    }
}

static BOOL valid(NSArray *axes, double limit) {
    if (![axes isKindOfClass:NSArray.class] || axes.count != 3) return NO;
    for (NSNumber *axis in axes) {
        if (![axis isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)axis) == CFBooleanGetTypeID()
            || !isfinite(axis.doubleValue) || fabs(axis.doubleValue) > limit) return NO;
    }
    return YES;
}

static NSDictionary *publish(NSArray<NSNumber *> *a, NSArray<NSNumber *> *r) {
    if ((!a && !r) || (a && !valid(a, 16)) || (r && !valid(r, 100))) return @{@"error":@"invalid_request"};
    @synchronized (subscriptions) {
        if (!granted()) return @{@"error":@"conflict"};
        NSTimeInterval time = NSProcessInfo.processInfo.systemUptime;
        if (a) {
            AppsimAcceleration *sample = [AppsimAcceleration new];
            sample.axes = (CMAcceleration){a[0].doubleValue, a[1].doubleValue, a[2].doubleValue};
            sample.time = time;
            latest[Acceleration] = sample;
        }
        if (r) {
            AppsimRotation *sample = [AppsimRotation new];
            sample.axes = (CMRotationRate){r[0].doubleValue, r[1].doubleValue, r[2].doubleValue};
            sample.time = time;
            latest[Rotation] = sample;
        }
        for (AppsimMotionSubscription *stream in subscriptions) {
            if (stream.sensor == Acceleration ? a : r) [stream offer:latest[stream.sensor]];
        }
    }
    return @{@"dispatched":@YES};
}

@interface AppsimShakeEvent : UIEvent
@property(nonatomic) NSTimeInterval time;
@end

@implementation AppsimShakeEvent
- (UIEventType)type { return UIEventTypeMotion; }
- (UIEventSubtype)subtype { return UIEventSubtypeMotionShake; }
- (NSTimeInterval)timestamp { return _time; }
@end

static NSDictionary *shake(void) {
    for (UIWindow *window in agent_windows().reverseObjectEnumerator) {
        if (!window.isKeyWindow) continue;
        UIResponder *target = nil;
        @try { target = [window valueForKey:@"firstResponder"]; }
        @catch (NSException *exception) { continue; }
        if (![target isKindOfClass:UIResponder.class] || !target.isFirstResponder) continue;
        AppsimShakeEvent *event = [AppsimShakeEvent new];
        event.time = NSProcessInfo.processInfo.systemUptime;
        [target motionBegan:UIEventSubtypeMotionShake withEvent:event];
        [target motionEnded:UIEventSubtypeMotionShake withEvent:event];
        ++shakes;
        return @{@"dispatched":@YES};
    }
    return @{@"error":@"no_focus"};
}

NSDictionary *appsim_motion_command(NSDictionary *request) {
    NSString *command = request[@"cmd"];
    BOOL write = [command isEqual:@"set_motion"];
    if (!write && ![command isEqual:@"motion"] && ![command isEqual:@"shake"]) return nil;
    if (!installed) return @{@"error":@"unsupported"};
    for (NSString *key in request) {
        if ([@[@"cmd", @"sequence", @"deadline", @"readOnly"] containsObject:key]) continue;
        if (write && ([key isEqual:@"acceleration"] || [key isEqual:@"rotation_rate"])) continue;
        return @{@"error":@"invalid_request"};
    }
    if (write) return publish(request[@"acceleration"], request[@"rotation_rate"]);
    return [command isEqual:@"motion"] ? report() : shake();
}
