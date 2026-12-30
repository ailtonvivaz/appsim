#import <WebKit/WebKit.h>

// Called on the main queue. The reply runs once on the same queue, even if
// WebKit never answers. A web tree always remains a partial observation.
void appsim_web_snapshot(NSArray<WKWebView *> *views, NSArray *nativeNodes,
                         NSDictionary *geometry, uint64_t deadline,
                         NSDictionary *(*surface)(void),
                         void (^reply)(NSDictionary *));
