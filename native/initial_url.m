#import "initial_url.h"
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

// The constructor runs before UIApplicationMain. Only the readiness flag is
// read outside the main thread. No state survives the process generation.
static _Atomic(bool) pending;
static UIOpenURLContext *initialContext;
static __weak UISceneSession *initialSession;
static id activationObserver;
static Method sceneInitializer, connectionCallback;
static IMP originalInitializer, originalCallback, originalContexts;
static char contextsKey;

BOOL appsim_initial_url_ready(void) {
    return !atomic_load(&pending);
}

// Compare each ABI type separately. Offsets in an Objective-C method encoding
// depend on the runtime. These callbacks have object arguments only.
static BOOL signature(Method method, const char *result, unsigned count) {
    if (!method || method_getNumberOfArguments(method) != count) return NO;
    char type[32];
    method_getReturnType(method, type, sizeof(type));
    if (strcmp(type, result)) return NO;
    for (unsigned i = 0; i < count; i++) {
        method_getArgumentType(method, i, type, sizeof(type));
        if (strcmp(type, i == 1 ? @encode(SEL) : @encode(id))) return NO;
    }
    return method_getImplementation(method) != NULL;
}

// URLContexts is read-only. Bind the immutable set to the specific options
// object the delegate actually receives. A delegate may read it more than
// once or retain its options. Other connections use the original getter.
static NSSet *contexts(UISceneConnectionOptions *options, SEL selector) {
    NSSet *attached = objc_getAssociatedObject(options, &contextsKey);
    return attached ?: ((NSSet *(*)(id, SEL))originalContexts)(options, selector);
}

static BOOL attach(UISceneConnectionOptions *options) {
    @try {
        if (![options isKindOfClass:UISceneConnectionOptions.class]) return NO;
        Method getter = class_getInstanceMethod(object_getClass(options), @selector(URLContexts));
        if (!signature(getter, @encode(id), 2) || options.URLContexts.count != 0) return NO;
        NSSet *values = [NSSet setWithObject:initialContext];
        objc_setAssociatedObject(options, &contextsKey, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        originalContexts = method_getImplementation(getter);
        method_setImplementation(getter, (IMP)contexts);
        return options.URLContexts == values && options.URLContexts.anyObject == initialContext;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

typedef void (*Connect)(id, SEL, UIScene *, UISceneSession *, UISceneConnectionOptions *);

static void connectScene(id delegate, SEL selector, UIScene *scene, UISceneSession *session,
                         UISceneConnectionOptions *options) {
    Connect original = (Connect)originalCallback;
    if (session != initialSession || !initialContext) {
        original(delegate, selector, scene, session, options);
        return;
    }
    if (!NSThread.isMainThread || ![scene isKindOfClass:UIWindowScene.class] ||
        scene.session != session || !attach(options)) _exit(78);
    // Restore before calling app code, which can synchronously connect another
    // scene. Never send a synthetic openURLContexts: event on activation.
    if (method_getImplementation(connectionCallback) == (IMP)connectScene)
        method_setImplementation(connectionCallback, originalCallback);
    initialContext = nil;
    initialSession = nil;
    original(delegate, selector, scene, session, options);
    atomic_store(&pending, false);
    [NSNotificationCenter.defaultCenter removeObserver:activationObserver];
    activationObserver = nil;
}

// UIKit's designated initializer consumes self and returns a retained scene.
// Both the replacement and the call through the original IMP must agree.
typedef id (*InitializeScene)(id __attribute__((ns_consumed)), SEL, UISceneSession *,
                              UISceneConnectionOptions *) __attribute__((ns_returns_retained));

static id initializeScene(id __attribute__((ns_consumed)) receiver, SEL selector,
                          UISceneSession *session, UISceneConnectionOptions *options)
    __attribute__((ns_returns_retained)) {
    InitializeScene original = (InitializeScene)originalInitializer;
    if (![session.role isEqualToString:UIWindowSceneSessionRoleApplication] || initialSession ||
        !initialContext) return original(receiver, selector, session, options);
    if (!NSThread.isMainThread) _exit(78);
    initialSession = session;
    if (method_getImplementation(sceneInitializer) == (IMP)initializeScene)
        method_setImplementation(sceneInitializer, originalInitializer);
    UIScene *scene = original(receiver, selector, session, options);
    if (![scene isKindOfClass:UIWindowScene.class]) _exit(78);
    Class delegate = object_getClass(scene.delegate) ?: session.configuration.delegateClass;
    connectionCallback = class_getInstanceMethod(delegate, @selector(scene:willConnectToSession:options:));
    if (!signature(connectionCallback, @encode(void), 5)) _exit(78);
    originalCallback = method_getImplementation(connectionCallback);
    method_setImplementation(connectionCallback, (IMP)connectScene);
    return scene;
}

BOOL appsim_initial_url_install(NSData *bytes) {
    if (!NSThread.isMainThread || !bytes.length || sceneInitializer) return NO;
    @try {
        NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
        if (!text.length) return NO;
        UIOpenURLContext *context = appsim_open_context(text);
        if (!context) return NO;
        Method initializer = class_getInstanceMethod(UIWindowScene.class,
                                                      @selector(initWithSession:connectionOptions:));
        if (!signature(initializer, @encode(id), 4)) return NO;
        // If UIKit bypasses either entry point, fail closed at activation
        // instead of silently starting with the wrong route.
        activationObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:UISceneDidActivateNotification object:nil queue:nil
            usingBlock:^(NSNotification *note) {
                UIScene *scene = note.object;
                if (atomic_load(&pending) && [scene isKindOfClass:UIWindowScene.class] &&
                    [scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) _exit(78);
            }];
        if (!activationObserver) return NO;
        atomic_store(&pending, true);
        initialContext = context;
        sceneInitializer = initializer;
        originalInitializer = method_getImplementation(initializer);
        method_setImplementation(initializer, (IMP)initializeScene);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}
