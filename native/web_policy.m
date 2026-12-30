#import "web_policy.h"
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#include <time.h>

// A web view uses a separate network process. Install a deny-by-default
// resource rule in each view, including forms, frames and page fetches.
// Never accept a pattern, URL or rule from the app or protocol client.
static NSString *ruleName;
static WKContentRuleList *policy;
static NSString *source;
static BOOL compiling, finished;
static char bound;

static void compilePolicy(void) {
    if (compiling || finished) return;
    compiling = YES;
    [WKContentRuleListStore.defaultStore compileContentRuleListForIdentifier:ruleName
        encodedContentRuleList:source completionHandler:^(WKContentRuleList *rules, NSError *error) {
            if (!error) policy = rules;
            finished = YES;
        }];
}

static BOOL bindController(WKUserContentController *controller) {
    if (!NSThread.isMainThread || !controller) return NO;
    if (objc_getAssociatedObject(controller, &bound)) return YES;
    compilePolicy();
    // A scene may create its first web view during startup. Never pass an
    // unfiltered configuration on timeout or compilation failure.
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    while (!finished && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start < 2000000000ULL)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, true);
    if (!policy) return NO;
    [controller addContentRuleList:policy];
    objc_setAssociatedObject(controller, &bound, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

@interface WKWebView (AppsimOffline)
- (instancetype)appsim_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)config
    __attribute__((objc_method_family(init)));
- (instancetype)appsim_initWithCoder:(NSCoder *)coder __attribute__((objc_method_family(init)));
@end

@implementation WKWebView (AppsimOffline)
- (instancetype)appsim_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)config {
    if (!bindController(config.userContentController)) return nil;
    return [self appsim_initWithFrame:frame configuration:config];
}

- (instancetype)appsim_initWithCoder:(NSCoder *)coder {
    self = [self appsim_initWithCoder:coder];
    return self && bindController(self.configuration.userContentController) ? self : nil;
}
@end

@implementation WKUserContentController (AppsimOffline)
- (void)appsim_removeAllContentRuleLists {
    [self appsim_removeAllContentRuleLists];
    if (objc_getAssociatedObject(self, &bound)) [self addContentRuleList:policy];
}

- (void)appsim_removeContentRuleList:(WKContentRuleList *)list {
    if (objc_getAssociatedObject(self, &bound) && [list.identifier isEqual:ruleName]) return;
    [self appsim_removeContentRuleList:list];
}
@end

static BOOL exchange(Class type, SEL original, SEL replacement) {
    Method a = class_getInstanceMethod(type, original);
    Method b = class_getInstanceMethod(type, replacement);
    if (!a || !b || strcmp(method_getTypeEncoding(a), method_getTypeEncoding(b))) return NO;
    // An initializer can be inherited. Exchange only on the intended class.
    if (class_addMethod(type, original, method_getImplementation(b), method_getTypeEncoding(b))) {
        method_setImplementation(b, method_getImplementation(a));
    } else {
        method_exchangeImplementations(a, b);
    }
    return YES;
}

BOOL appsim_web_limit(const char *port) {
    size_t length = strlen(port);
    if (!length || length > 5 || strspn(port, "0123456789") != length) return NO;
    unsigned number = (unsigned)atoi(port);
    if (!number || number > UINT16_MAX) return NO;
    ruleName = [NSString stringWithFormat:@"org.appsim.offline.%u", number];
    NSMutableArray *rules = [NSMutableArray arrayWithObject:
        @{@"trigger":@{@"url-filter":@".*"}, @"action":@{@"type":@"block"}}];
    NSMutableArray *exceptions = [@[@"^about:", @"^data:", @"^blob:", @"^file:///"] mutableCopy];
    for (NSString *host in @[@"localhost", @"127[.]0[.]0[.]1", @"\\[::1\\]"]) {
        [exceptions addObject:[NSString stringWithFormat:@"^https?://%@:%u/", host, number]];
        // WebKit serializes a scheme's default port without the suffix.
        if (number == 80 || number == 443) {
            NSString *scheme = number == 80 ? @"http" : @"https";
            [exceptions addObject:[NSString stringWithFormat:@"^%@://%@/", scheme, host]];
        }
    }
    for (NSString *pattern in exceptions) {
        [rules addObject:@{@"trigger":@{@"url-filter":pattern},
                           @"action":@{@"type":@"ignore-previous-rules"}}];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:rules options:0 error:nil];
    source = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!source ||
        !exchange(WKWebView.class, @selector(initWithFrame:configuration:),
                                   @selector(appsim_initWithFrame:configuration:)) ||
        !exchange(WKWebView.class, @selector(initWithCoder:), @selector(appsim_initWithCoder:)) ||
        !exchange(WKUserContentController.class, @selector(removeAllContentRuleLists),
                                                  @selector(appsim_removeAllContentRuleLists)) ||
        !exchange(WKUserContentController.class, @selector(removeContentRuleList:),
                                                  @selector(appsim_removeContentRuleList:))) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ compilePolicy(); });
    return YES;
}
