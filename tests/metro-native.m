// Foundation-only checks for unsupported and ambiguous SDK inputs. The
// end-to-end test separately exercises the real React Native runtime.
#import "../native/metro.h"
#include <assert.h>

@interface RCTBundleURLProvider : NSObject
@property(readonly) NSString *jsLocation, *packagerScheme, *guessPackagerHost;
@end
@implementation RCTBundleURLProvider
- (NSString *)jsLocation { return @"unconfigured"; }
- (NSString *)packagerScheme { return @"https"; }
- (NSString *)guessPackagerHost { return @"unused"; }
@end
@interface RCTDevSettingsUserDefaultsDataSource : NSObject
@end
@implementation RCTDevSettingsUserDefaultsDataSource
@end
@interface RCTDevSupportHttpHeaders : NSObject
- (void)applyHeadersToRequest:(NSMutableURLRequest *)request;
@end
@implementation RCTDevSupportHttpHeaders
- (void)applyHeadersToRequest:(NSMutableURLRequest *)request {
    [request setValue:@"kept" forHTTPHeaderField:@"X-Fixture"];
}
@end
@interface TestBridge : NSObject
@property(nonatomic, strong) NSURL *bundleURL;
@end
@implementation TestBridge
@end

static int reloads;
void RCTTriggerReloadCommandListeners(NSString *reason) { reloads++; }

static NSDictionary *readStatus(void) {
    return appsim_metro_command(@{@"cmd": @"metro"});
}

static void load(NSString *url) {
    TestBridge *bridge = [TestBridge new];
    bridge.bundleURL = [NSURL URLWithString:url];
    [NSNotificationCenter.defaultCenter postNotificationName:@"RCTJavaScriptDidLoadNotification"
        object:bridge userInfo:@{@"bridge": bridge}];
}

static NSString *inspector(NSString *url) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [[RCTDevSupportHttpHeaders new] applyHeadersToRequest:request];
    assert([[request valueForHTTPHeaderField:@"X-Fixture"] isEqual:@"kept"]);
    return request.URL.absoluteString;
}

int main(void) {
    @autoreleasepool {
        assert(!appsim_metro_install(0));
        assert(appsim_metro_install(12345));
        assert(!appsim_metro_install(12345));
        assert(!appsim_metro_command(@{@"cmd": @"tree"}));
        assert([readStatus()[@"state"] isEqual:@"pending"]);
        RCTBundleURLProvider *provider = [RCTBundleURLProvider new];
        assert([provider.jsLocation isEqual:@"127.0.0.1:12345"]);
        assert([provider.packagerScheme isEqual:@"http"]);
        assert(!provider.guessPackagerHost);
        NSString *other = @"http://127.0.0.1:12346/inspector/device?device=other";
        assert([inspector(other) isEqual:other]);
        NSString *url = @"http://127.0.0.1:12345/inspector/device?device=original";
        NSString *endpoint = inspector(url);
        assert(![endpoint isEqual:url] && [endpoint isEqual:inspector(url)]);
        for (NSString *source in @[
            @"http://127.0.0.1:12346/index.bundle?platform=ios&dev=true",
            @"http://127.0.0.1:12345/index.bundle?platform=android&dev=true",
            @"http://127.0.0.1:12345/index.bundle?platform=ios&dev=false",
            @"http://127.0.0.1:12345/index.bundle?platform=ios&dev=true&dev=true",
            @"http://127.0.0.1:12345/index.bundle?platform=ios",
            @"http://example.org:12345/index.bundle?platform=ios&dev=true",
            @"http://127.0.0.1:12345/payload?platform=ios&dev=true",
        ]) {
            load(source);
            assert([readStatus()[@"state"] isEqual:@"other"]);
            assert(![readStatus()[@"can_reload"] boolValue] && !readStatus()[@"inspector_device_id"]);
        }
        load(@"file:///main.jsbundle");
        assert([readStatus()[@"state"] isEqual:@"bundled"]);
        assert(![readStatus()[@"can_reload"] boolValue] && !readStatus()[@"inspector_device_id"]);
        load(@"http://127.0.0.1:12345/index.bundle?platform=ios&dev=true");
        NSDictionary *development = readStatus();
        assert([development[@"state"] isEqual:@"development"]);
        assert([development[@"can_reload"] boolValue]);
        assert([endpoint hasSuffix:development[@"inspector_device_id"]]);
        NSDictionary *stale = @{@"cmd": @"metro_reload", @"revision": @1};
        assert([appsim_metro_command(stale)[@"error"] isEqual:@"stale_target"]);
        assert(!reloads);
        NSDictionary *current = @{@"cmd": @"metro_reload", @"revision": development[@"revision"]};
        assert([appsim_metro_command(current)[@"dispatched"] boolValue] && reloads == 1);
        assert([readStatus()[@"state"] isEqual:@"reloading"]);
        assert([appsim_metro_command(current)[@"error"] isEqual:@"unsupported"] && reloads == 1);
        [NSNotificationCenter.defaultCenter postNotificationName:@"RCTJavaScriptDidFailToLoadNotification" object:nil];
        assert([readStatus()[@"state"] isEqual:@"failed"]);
    }
    return 0;
}
