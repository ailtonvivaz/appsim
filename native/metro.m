#import "metro.h"

#import <dlfcn.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static uint16_t metroPort;
static NSString *metroHost;
static NSString *inspectorID;
static atomic_bool requestedInspector;

// Only the main queue reads or mutates load and reload state.
static NSString *state;
static uint64_t revision;
static void (*triggerReload)(NSString *);

// Keep React Native optional. Unknown signatures disable the corresponding
// integration, including when a future release removes an entry point.
static Method getter(Class cls, SEL selector) {
    Method method = class_getInstanceMethod(cls, selector);
    char type[16] = {0};
    if (!method || method_getNumberOfArguments(method) != 2) return NULL;
    method_getReturnType(method, type, sizeof(type));
    return type[0] == '@' ? method : NULL;
}

static id location(id self, SEL cmd) { return metroHost; }
static id scheme(id self, SEL cmd) { return @"http"; }
static id noFallback(id self, SEL cmd) { return nil; }

static BOOL localURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return !url.user && !url.password && [url.scheme.lowercaseString isEqual:@"http"] &&
           url.port.integerValue == metroPort &&
           ([host isEqual:@"127.0.0.1"] || [host isEqual:@"localhost"] || [host isEqual:@"::1"]);
}

static BOOL developmentBundle(NSURL *url) {
    if (!localURL(url) || ![url.path hasSuffix:@".bundle"]) return NO;
    BOOL ios = NO, dev = NO;
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
        if ([item.name isEqual:@"platform"]) {
            if (ios || ![item.value isEqual:@"ios"]) return NO;
            ios = YES;
        }
        if ([item.name isEqual:@"dev"]) {
            if (dev || ![item.value isEqual:@"true"]) return NO;
            dev = YES;
        }
    }
    return ios && dev;
}

static void (*originalHeaders)(id, SEL, NSMutableURLRequest *);

// Metro uses the logical device ID as a map key. Two concurrent processes
// running the same bundle can otherwise replace one another. Scope the ID to
// this launch and keep RN's own open-debugger action pointed at that device.
static void applyHeaders(id self, SEL cmd, NSMutableURLRequest *request) {
    originalHeaders(self, cmd, request);
    NSURL *url = request.URL;
    if (!localURL(url)) return;
    BOOL inspector = [url.path isEqual:@"/inspector/device"];
    if (!inspector && ![url.path isEqual:@"/open-debugger"]) return;
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSMutableArray *items = [NSMutableArray array];
    BOOL found = NO;
    for (NSURLQueryItem *item in components.queryItems) {
        if ([item.name isEqual:@"device"]) {
            if (found || !item.value.length) return;
            found = YES;
            [items addObject:[NSURLQueryItem queryItemWithName:@"device" value:inspectorID]];
        } else {
            [items addObject:item];
        }
    }
    if (!found) return;
    components.queryItems = items;
    if (!components.URL) return;
    request.URL = components.URL;
    if (inspector) atomic_store(&requestedInspector, true);
}

static void installInspectorID(void) {
    Class cls = objc_lookUpClass("RCTDevSupportHttpHeaders");
    SEL selector = sel_registerName("applyHeadersToRequest:");
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != 3) return;
    char result[16] = {0}, parameter[16] = {0};
    method_getReturnType(method, result, sizeof(result));
    method_getArgumentType(method, 2, parameter, sizeof(parameter));
    if (result[0] != 'v' || parameter[0] != '@') return;
    inspectorID = [NSUUID.UUID.UUIDString.lowercaseString stringByReplacingOccurrencesOfString:@"-" withString:@""];
    originalHeaders = (void *)method_getImplementation(method);
    class_replaceMethod(cls, selector, (IMP)applyHeaders, method_getTypeEncoding(method));
}

static void loaded(NSNotification *note) {
    // The legacy bridge and the bridgeless bridge proxy both expose the
    // effective bundleURL. Never send that URL or its query to the client.
    revision++;
    state = @"other";
    id bridge = note.userInfo[@"bridge"];
    SEL selector = sel_registerName("bundleURL");
    Method method = getter(object_getClass(bridge), selector);
    if (!method) return;
    @try {
        id (*readURL)(id, SEL) = (void *)method_getImplementation(method);
        NSURL *url = readURL(bridge, selector);
        if (![url isKindOfClass:NSURL.class]) return;
        if (url.isFileURL) state = @"bundled";
        else if (developmentBundle(url)) state = @"development";
    } @catch (NSException *exception) {
        // A stale bridge is insufficient evidence for a reload.
    }
}

static void observe(NSString *name, void (^handler)(NSNotification *)) {
    // A failure may be posted by the JS loader while the UI is waiting for
    // it. Never synchronously wait for the main queue from the posting thread.
    [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil
        usingBlock:^(NSNotification *note) {
            if (NSThread.isMainThread) handler(note);
            else dispatch_async(dispatch_get_main_queue(), ^{ handler(note); });
        }];
}

BOOL appsim_metro_install(uint16_t port) {
    if (!port || metroPort) return NO;
    metroPort = port;
    state = @"unavailable";
    Class provider = objc_lookUpClass("RCTBundleURLProvider");
    if (!provider && !objc_lookUpClass("RCTBridge")) return YES;
    state = @"pending";
    Method host = getter(provider, sel_registerName("jsLocation"));
    Method protocol = getter(provider, sel_registerName("packagerScheme"));
    Method fallback = getter(provider, sel_registerName("guessPackagerHost"));
    if (host && protocol && fallback && objc_lookUpClass("RCTDevSettingsUserDefaultsDataSource")) {
        // Leave RN's status probe, bundle root, dev flags and file fallback to
        // the app. Suppress its implicit ip.txt / default-port search.
        metroHost = [NSString stringWithFormat:@"127.0.0.1:%u", port];
        class_replaceMethod(provider, method_getName(host), (IMP)location, method_getTypeEncoding(host));
        class_replaceMethod(provider, method_getName(protocol), (IMP)scheme, method_getTypeEncoding(protocol));
        class_replaceMethod(provider, method_getName(fallback), (IMP)noFallback, method_getTypeEncoding(fallback));
        triggerReload = dlsym(RTLD_DEFAULT, "RCTTriggerReloadCommandListeners");
        installInspectorID();
    }
    observe(@"RCTJavaScriptDidLoadNotification", ^(NSNotification *note) { loaded(note); });
    observe(@"RCTJavaScriptDidFailToLoadNotification", ^(NSNotification *note) { state = @"failed"; });
    observe(@"RCTTriggerReloadCommandNotification", ^(NSNotification *note) { state = @"reloading"; });
    return YES;
}

NSDictionary *appsim_metro_command(NSDictionary *request) {
    NSString *command = request[@"cmd"];
    if (![command isEqual:@"metro"] && ![command isEqual:@"metro_reload"]) return nil;
    if (!metroPort) return @{@"error": @"unsupported"};
    BOOL development = [state isEqual:@"development"];
    BOOL canReload = development && triggerReload != NULL;
    if ([command isEqual:@"metro"]) {
        NSMutableDictionary *status = [@{@"state": state, @"revision": @(revision),
                                          @"can_reload": @(canReload)} mutableCopy];
        if (development && atomic_load(&requestedInspector)) status[@"inspector_device_id"] = inspectorID;
        return status;
    }
    if (!canReload) return @{@"error": @"unsupported"};
    if ([request[@"revision"] unsignedLongLongValue] != revision) return @{@"error": @"stale_target"};
    state = @"reloading";
    triggerReload(@"Local development reload");
    return @{@"dispatched": @YES};
}
