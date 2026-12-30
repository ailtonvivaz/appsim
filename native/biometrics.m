#import "biometrics.h"
#import <LocalAuthentication/LocalAuthentication.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

typedef void (^BiometricReply)(BOOL, NSError *);
enum { Lockout = 5 };
static const uint64_t MaxPrompt = (UINT64_C(1) << 53) - 1;

// All access to simulated state, including app calls on background threads,
// is serialized on this class. An app owns its context's lifetime. The
// pending slot retains the completion block but never the context or reason.
@interface AppSimBiometricContext : NSObject
@property(nonatomic) BOOL invalidated;
@property(nonatomic) BOOL noninteractive;
@property(nonatomic) LABiometryType observed;
@property(nonatomic) uint64_t prompt;
@end

static LABiometryType sensor = LABiometryTypeFaceID;
static BOOL installed, enrolled;
static NSUInteger failures;
static uint64_t lastPrompt, activePrompt;
static BiometricReply pending;
static dispatch_queue_t callbacks;

static NSError *failure(NSInteger code) {
    return code ? [NSError errorWithDomain:LAErrorDomain code:code userInfo:nil] : nil;
}

static void deliver(BiometricReply reply, NSInteger code) {
    if (reply) dispatch_async(callbacks, ^{ reply(code == 0, failure(code)); });
}

// Claim exactly one reply under the lock. Invoke it only after unlocking.
static BiometricReply take(uint64_t prompt) {
    if (!prompt || prompt != activePrompt) return nil;
    BiometricReply reply = pending;
    pending = nil;
    activePrompt = 0;
    return reply;
}

@implementation AppSimBiometricContext
- (void)dealloc {
    if (!_prompt) return;
    BiometricReply reply;
    @synchronized (AppSimBiometricContext.class) { reply = take(_prompt); }
    deliver(reply, LAErrorAppCancel);
}
@end

// Caller holds the class lock. Associated state cannot leak across a reused
// object address, and releasing an outstanding context cancels its own slot.
static AppSimBiometricContext *stateFor(LAContext *context) {
    static char key;
    AppSimBiometricContext *state = objc_getAssociatedObject(context, &key);
    if (!state) {
        state = [AppSimBiometricContext new];
        objc_setAssociatedObject(context, &key, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static NSInteger preflight(AppSimBiometricContext *state, LAPolicy policy) {
    if (state.invalidated) return LAErrorInvalidContext;
    if (policy != LAPolicyDeviceOwnerAuthenticationWithBiometrics &&
        policy != LAPolicyDeviceOwnerAuthentication) return LAErrorBiometryNotAvailable;
    state.observed = sensor;
    if (sensor == LABiometryTypeNone) return LAErrorBiometryNotAvailable;
    if (!enrolled) return LAErrorBiometryNotEnrolled;
    if (failures == Lockout) return LAErrorBiometryLockout;
    return 0;
}

static void evaluate(LAContext *context, LAPolicy policy, NSString *reason, BiometricReply reply) {
    if (!reason.length || !reply) {
        [NSException raise:NSInvalidArgumentException format:@"A reason and reply are required."];
        return;
    }
    BiometricReply callback = [reply copy];
    NSInteger code;
    @synchronized (AppSimBiometricContext.class) {
        AppSimBiometricContext *state = stateFor(context);
        code = preflight(state, policy);
        if (!code && state.noninteractive) code = LAErrorNotInteractive;
        if (!code && (pending || lastPrompt >= MaxPrompt)) code = LAErrorSystemCancel;
        if (!code) {
            state.prompt = activePrompt = ++lastPrompt;
            pending = callback;
            return;
        }
    }
    deliver(callback, code);
}

static NSDictionary *enrollment(NSDictionary *request) {
    NSString *name = request[@"sensor"];
    NSNumber *value = request[@"enrolled"];
    if (![value isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID())
        return @{@"error": @"invalid_request"};
    LABiometryType next;
    if ([name isEqual:@"face_id"]) next = LABiometryTypeFaceID;
    else if ([name isEqual:@"touch_id"]) next = LABiometryTypeTouchID;
    else if ([name isEqual:@"none"] && !value.boolValue) next = LABiometryTypeNone;
    else return @{@"error": @"invalid_request"};
    @synchronized (AppSimBiometricContext.class) {
        if (pending) return @{@"error": @"conflict"};
        sensor = next;
        enrolled = value.boolValue;
        failures = 0;
    }
    return @{@"dispatched": @YES};
}

static NSDictionary *response(NSDictionary *request) {
    NSNumber *prompt = request[@"prompt"];
    if (![prompt isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)prompt) == CFBooleanGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)prompt) ||
        prompt.longLongValue <= 0 || prompt.unsignedLongLongValue > MaxPrompt)
        return @{@"error": @"invalid_request"};
    NSString *outcome = request[@"outcome"];
    NSInteger code;
    if ([outcome isEqual:@"match"]) code = 0;
    else if ([outcome isEqual:@"non-match"]) code = LAErrorAuthenticationFailed;
    else if ([outcome isEqual:@"cancel"]) code = LAErrorUserCancel;
    else if ([outcome isEqual:@"lockout"]) code = LAErrorBiometryLockout;
    else return @{@"error": @"invalid_request"};
    BiometricReply reply;
    @synchronized (AppSimBiometricContext.class) {
        reply = take(prompt.unsignedLongLongValue);
        if (!reply) return @{@"error": @"stale_target"};
        if (!code) failures = 0;
        if (code == LAErrorAuthenticationFailed && ++failures == Lockout)
            code = LAErrorBiometryLockout;
        if (code == LAErrorBiometryLockout) failures = Lockout;
    }
    deliver(reply, code);
    return @{@"dispatched": @YES};
}

NSDictionary *appsim_biometrics_command(NSDictionary *request) {
    NSString *command = request[@"cmd"];
    BOOL enroll = [command isEqual:@"biometric_enrollment"];
    BOOL respond = [command isEqual:@"biometric_response"];
    if (!enroll && !respond && ![command isEqual:@"biometrics"]) return nil;
    if (!installed) return @{@"error": @"unsupported"};
    if (enroll) return enrollment(request);
    if (respond) return response(request);
    @synchronized (AppSimBiometricContext.class) {
        NSString *name = sensor == LABiometryTypeTouchID ? @"touch_id" :
                         sensor == LABiometryTypeFaceID ? @"face_id" : @"none";
        return @{@"sensor": name, @"enrolled": @(enrolled), @"locked_out": failures == Lockout ? @YES : @NO,
                 @"failures": @(failures), @"prompt": @(activePrompt)};
    }
}

// Check the ABI before installing the app-local test adapters. Encodings
// below specify the return type followed by arguments after self and _cmd.
// Accept the runtime's signedness and block annotation variants.
static BOOL compatible(const char *type, char kind) {
    type += strspn(type, "rnNoORV");
    switch (kind) {
        case 'B': return !strcmp(type, "B") || !strcmp(type, "c");
        case 'q': return !strcmp(type, "q") || !strcmp(type, "Q");
        case '@': return *type == '@' && (type[1] == '\0' || type[1] == '"');
        case '?': return !strcmp(type, "@") || !strncmp(type, "@?", 2);
        case 'E': return *type == '^' && compatible(type + 1, '@');
        case 'P': return *type == '^' && (type[1] == '{' || type[1] == 'v');
        default: return type[0] == kind && !type[1];
    }
}

static BOOL installAdapter(SEL name, const char *signature, id block) {
    Method method = class_getInstanceMethod(LAContext.class, name);
    if (!method || !method_getImplementation(method) || !method_getTypeEncoding(method) ||
        method_getNumberOfArguments(method) != strlen(signature) + 1) return NO;
    char type[256] = {0};
    method_getReturnType(method, type, sizeof type - 1);
    if (!compatible(type, signature[0])) return NO;
    for (unsigned i = 1; signature[i]; ++i) {
        method_getArgumentType(method, i + 1, type, sizeof type - 1);
        if (!compatible(type, signature[i])) return NO;
    }
    IMP implementation = imp_implementationWithBlock(block);
    if (!implementation) return NO;
    class_replaceMethod(LAContext.class, name, implementation, method_getTypeEncoding(method));
    return method_getImplementation(class_getInstanceMethod(LAContext.class, name)) == implementation;
}

BOOL appsim_biometrics_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        callbacks = dispatch_queue_create("appsim.biometric-replies", DISPATCH_QUEUE_SERIAL);
        if (!callbacks) return;
        arc4random_buf(&lastPrompt, sizeof lastPrompt);
        lastPrompt &= MaxPrompt >> 1;
        if (!installAdapter(@selector(canEvaluatePolicy:error:), "BqE",
                ^BOOL(LAContext *context, LAPolicy policy, NSError *__autoreleasing *error) {
            NSInteger code;
            @synchronized (AppSimBiometricContext.class) { code = preflight(stateFor(context), policy); }
            if (error) *error = failure(code);
            return !code;
        })) return;
        if (!installAdapter(@selector(evaluatePolicy:localizedReason:reply:), "vq@?",
                ^(LAContext *context, LAPolicy policy, NSString *reason, BiometricReply reply) {
            evaluate(context, policy, reason, reply);
        })) return;
        if (!installAdapter(@selector(invalidate), "v", ^(LAContext *context) {
            BiometricReply reply;
            @synchronized (AppSimBiometricContext.class) {
                AppSimBiometricContext *state = stateFor(context);
                state.invalidated = YES;
                reply = take(state.prompt);
            }
            deliver(reply, LAErrorAppCancel);
        })) return;
        if (!installAdapter(@selector(biometryType), "q", ^LABiometryType(LAContext *context) {
            @synchronized (AppSimBiometricContext.class) { return stateFor(context).observed; }
        })) return;
        if (!installAdapter(@selector(interactionNotAllowed), "B", ^BOOL(LAContext *context) {
            @synchronized (AppSimBiometricContext.class) { return stateFor(context).noninteractive; }
        })) return;
        if (!installAdapter(@selector(setInteractionNotAllowed:), "vB", ^(LAContext *context, BOOL value) {
            @synchronized (AppSimBiometricContext.class) { stateFor(context).noninteractive = value; }
        })) return;
        // Unsupported credential and access-control operations fail locally.
        // A simulated match must never satisfy access to a protected item.
        if (!installAdapter(@selector(setCredential:type:), "B@q",
                ^BOOL(__unused LAContext *context, __unused NSData *data, __unused LACredentialType type) {
            return NO;
        })) return;
        if (!installAdapter(@selector(isCredentialSet:), "Bq",
                ^BOOL(__unused LAContext *context, __unused LACredentialType type) {
            return NO;
        })) return;
        if (!installAdapter(@selector(evaluateAccessControl:operation:localizedReason:reply:), "vPq@?",
                ^(__unused LAContext *context, __unused SecAccessControlRef control,
                  __unused LAAccessControlOperation operation, __unused NSString *reason, BiometricReply reply) {
            deliver(reply, LAErrorAuthenticationFailed);
        })) return;
        if (!installAdapter(@selector(evaluatedPolicyDomainState), "@", ^id(__unused LAContext *context) {
            return nil;
        })) return;
        if (@available(macCatalyst 18.0, *)) {
            if (!installAdapter(@selector(domainState), "@", ^id(__unused LAContext *context) {
                return nil;
            })) return;
        }
        installed = YES;
    });
    return installed;
}
