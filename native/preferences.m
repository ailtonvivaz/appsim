// The preferences daemon resolves its own home directory. Pass the app's
// container on each CF request and bind Foundation defaults to the same URL.
// Leave writes, registration domains, KVO and change notifications to Foundation.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

// The launcher supplies an absolute, canonical instance directory. Capture it
// once, before app code can change its environment. A missing private home must
// never select the account's preference container as a fallback.
static NSString *homePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *base = getenv("APPSIM_DIR");
        if (!base || base[0] != '/') _exit(77);
        int root = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
        if (root < 0) _exit(77);
        int home = openat(root, "home", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        struct stat parent, directory;
        if (home < 0 || fstat(root, &parent) || fstat(home, &directory) ||
            parent.st_uid != geteuid() || directory.st_uid != parent.st_uid ||
            parent.st_dev != directory.st_dev || ((parent.st_mode | directory.st_mode) & 0077))
            _exit(77);
        close(home);
        close(root);
        NSString *instance = CFBridgingRelease(
            CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, base));
        path = [instance stringByAppendingPathComponent:@"home"];
        if (!path) _exit(77);
    });
    return path;
}

static NSURL *homeURL(void) {
    static NSURL *url;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        url = [NSURL fileURLWithPath:homePath() isDirectory:YES];
        if (!url) _exit(77);
    });
    return url;
}

static BOOL systemDomain(NSString *name) {
    return [name hasPrefix:@"com.apple."] || [name isEqualToString:NSGlobalDomain] ||
           [name isEqualToString:@"Apple Global Domain"];
}

// The prepared bundle already has an instance-specific identifier. Preserve
// it and every suite name so a stopped clone can remap the original domain.
// Reads of system settings remain subject to the launcher's sandbox policy.
static CFStringRef containerFor(CFStringRef application) {
    if (!application || CFEqual(application, kCFPreferencesAnyApplication)) return NULL;
    if (!CFEqual(application, kCFPreferencesCurrentApplication) &&
        systemDomain((__bridge NSString *)application)) return NULL;
    return (__bridge CFStringRef)homePath();
}

extern CFPropertyListRef _CFPreferencesCopyAppValueWithContainer(
    CFStringRef, CFStringRef, CFStringRef) CF_RETURNS_RETAINED;
extern void _CFPreferencesSetAppValueWithContainer(
    CFStringRef, CFPropertyListRef, CFStringRef, CFStringRef);
extern Boolean _CFPreferencesAppSynchronizeWithContainer(CFStringRef, CFStringRef);
extern CFPropertyListRef _CFPreferencesCopyValueWithContainer(
    CFStringRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef) CF_RETURNS_RETAINED;
extern void _CFPreferencesSetValueWithContainer(
    CFStringRef, CFPropertyListRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef);
extern Boolean _CFPreferencesSynchronizeWithContainer(
    CFStringRef, CFStringRef, CFStringRef, CFStringRef);
extern CFDictionaryRef _CFPreferencesCopyMultipleWithContainer(
    CFArrayRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef) CF_RETURNS_RETAINED;
extern void _CFPreferencesSetMultipleWithContainer(
    CFDictionaryRef, CFArrayRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef);

static CFPropertyListRef copyAppValue(CFStringRef key, CFStringRef app) {
    return _CFPreferencesCopyAppValueWithContainer(key, app, containerFor(app));
}

static void setAppValue(CFStringRef key, CFPropertyListRef value, CFStringRef app) {
    _CFPreferencesSetAppValueWithContainer(key, value, app, containerFor(app));
}

static Boolean syncApp(CFStringRef app) {
    return _CFPreferencesAppSynchronizeWithContainer(app, containerFor(app));
}

static CFPropertyListRef copyValue(CFStringRef key, CFStringRef app, CFStringRef user,
                                   CFStringRef host) {
    return _CFPreferencesCopyValueWithContainer(key, app, user, host, containerFor(app));
}

static void setValue(CFStringRef key, CFPropertyListRef value, CFStringRef app, CFStringRef user,
                     CFStringRef host) {
    _CFPreferencesSetValueWithContainer(key, value, app, user, host, containerFor(app));
}

static Boolean syncDomain(CFStringRef app, CFStringRef user, CFStringRef host) {
    return _CFPreferencesSynchronizeWithContainer(app, user, host, containerFor(app));
}

static CFDictionaryRef copyMultiple(CFArrayRef keys, CFStringRef app, CFStringRef user,
                                    CFStringRef host) {
    return _CFPreferencesCopyMultipleWithContainer(keys, app, user, host, containerFor(app));
}

static void setMultiple(CFDictionaryRef values, CFArrayRef removed, CFStringRef app,
                        CFStringRef user, CFStringRef host) {
    _CFPreferencesSetMultipleWithContainer(values, removed, app, user, host, containerFor(app));
}

#define INTERPOSE(local, system) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *replacement, *original; } hook_##system = \
        {(const void *)(local), (const void *)(system)}

INTERPOSE(copyAppValue, CFPreferencesCopyAppValue);
INTERPOSE(setAppValue, CFPreferencesSetAppValue);
INTERPOSE(syncApp, CFPreferencesAppSynchronize);
INTERPOSE(copyValue, CFPreferencesCopyValue);
INTERPOSE(setValue, CFPreferencesSetValue);
INTERPOSE(syncDomain, CFPreferencesSynchronize);
INTERPOSE(copyMultiple, CFPreferencesCopyMultiple);
INTERPOSE(setMultiple, CFPreferencesSetMultiple);

@interface NSUserDefaults (AppsimPreferenceContainer)
- (instancetype)_initWithSuiteName:(NSString *)name container:(NSURL *)url;
- (NSURL *)_container;
- (void)_setContainer:(NSURL *)url;
@end

// Initializers consume the original receiver and return a retained object,
// which may differ from that receiver. Preserve both conventions across IMPs.
#define CONSUMED __attribute__((ns_consumed))
typedef NSUserDefaults *(*InitDefaults)(id CONSUMED, SEL) NS_RETURNS_RETAINED;
typedef NSUserDefaults *(*InitSuite)(id CONSUMED, SEL, NSString *) NS_RETURNS_RETAINED;
typedef NSUserDefaults *(*InitContainer)(id CONSUMED, SEL, NSString *, NSURL *) NS_RETURNS_RETAINED;
typedef NSDictionary *(*ReadDomain)(id, SEL, NSString *);

static InitDefaults originalInit;
static InitSuite originalSuite;
static InitContainer originalContainer;
static ReadDomain originalDomain;

static void bindDefaults(NSUserDefaults *defaults) {
    if (defaults && ![defaults _container]) [defaults _setContainer:homeURL()];
}

static NS_RETURNS_RETAINED NSUserDefaults *initDefaults(id CONSUMED receiver, SEL selector) {
    NSUserDefaults *defaults = originalInit(receiver, selector);
    bindDefaults(defaults);
    return defaults;
}

static NS_RETURNS_RETAINED NSUserDefaults *initSuite(id CONSUMED receiver, SEL selector,
                                                     NSString *name) {
    NSUserDefaults *defaults = originalSuite(receiver, selector, name);
    if (!systemDomain(name)) bindDefaults(defaults);
    return defaults;
}

static NS_RETURNS_RETAINED NSUserDefaults *initContainer(id CONSUMED receiver, SEL selector,
                                                         NSString *name, NSURL *url) {
    if (!url && !systemDomain(name)) url = homeURL();
    return originalContainer(receiver, selector, name, url);
}

static NSDictionary *readDomain(id receiver, SEL selector, NSString *name) {
    if (!name || systemDomain(name)) return originalDomain(receiver, selector, name);
    NSDictionary *domain = CFBridgingRelease(copyMultiple(NULL, (__bridge CFStringRef)name,
        kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    return domain.count ? domain : nil;
}

static Method requiredMethod(Class cls, SEL selector, unsigned arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != arguments ||
        !method_getImplementation(method) || !method_getTypeEncoding(method)) _exit(77);
    return method;
}

static void install(Class cls, Method method, IMP replacement) {
    // Replacing on NSUserDefaults itself leaves inherited implementations
    // on NSObject and other classes untouched.
    SEL selector = method_getName(method);
    class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
    if (class_getMethodImplementation(cls, selector) != replacement) _exit(77);
}

__attribute__((constructor)) static void installPreferences(void) {
    @autoreleasepool {
        homeURL();
        Class cls = NSUserDefaults.class;
        requiredMethod(cls, @selector(_container), 2);
        requiredMethod(cls, @selector(_setContainer:), 3);
        Method container = requiredMethod(cls, @selector(_initWithSuiteName:container:), 4);
        Method standard = requiredMethod(cls, @selector(init), 2);
        Method suite = requiredMethod(cls, @selector(initWithSuiteName:), 3);
        Method domain = requiredMethod(cls, @selector(persistentDomainForName:), 3);
        originalContainer = (InitContainer)method_getImplementation(container);
        originalInit = (InitDefaults)method_getImplementation(standard);
        originalSuite = (InitSuite)method_getImplementation(suite);
        originalDomain = (ReadDomain)method_getImplementation(domain);
        install(cls, container, (IMP)initContainer);
        install(cls, standard, (IMP)initDefaults);
        install(cls, suite, (IMP)initSuite);
        install(cls, domain, (IMP)readDomain);
        // Foundation may have created the singleton before this constructor.
        bindDefaults(NSUserDefaults.standardUserDefaults);
    }
}
