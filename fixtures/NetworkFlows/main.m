// Unconfigured builds are inert. Tests supply their own ephemeral listener.
#import <UIKit/UIKit.h>

@interface NetworkScreen : UIViewController <NSURLSessionTaskDelegate>
@property(nonatomic, strong) UILabel *state;
@property(nonatomic) NSInteger port;
@property(nonatomic) NSUInteger pending;
@property(nonatomic) BOOL failed;
@end

@implementation NetworkScreen
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.state = [[UILabel alloc] initWithFrame:CGRectMake(24, 82, 304, 40)];
    self.state.accessibilityIdentifier = @"state";
    self.state.text = @"Unconfigured";
    [self.view addSubview:self.state];
    NSNumber *port = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FixturePort"];
    if (![port isKindOfClass:NSNumber.class] || port.integerValue < 1 ||
        port.integerValue > UINT16_MAX || port.doubleValue != port.integerValue) return;
    self.port = port.integerValue;
    self.state.text = @"Ready";
    NSUInteger row = 0;
    for (NSString *action in @[@"ordinary", @"preview", @"hidden", @"binary", @"large",
                               @"private", @"proxy", @"burst"]) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.accessibilityIdentifier = action;
        button.frame = CGRectMake(24, 128 + 52 * row++, 304, 46);
        [button setTitle:action forState:UIControlStateNormal];
        [button addTarget:self action:@selector(run:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
    }
}

- (void)run:(UIButton *)button {
    if (self.pending) return;
    NSString *action = button.accessibilityIdentifier;
    BOOL proxy = [action isEqual:@"proxy"];
    BOOL burst = [action isEqual:@"burst"];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.connectionProxyDictionary = @{@"HTTPEnable":@NO, @"HTTPSEnable":@NO, @"SOCKSEnable":@NO,
        @"ProxyAutoConfigEnable":@NO, @"ProxyAutoDiscoveryEnable":@NO};
    config.waitsForConnectivity = NO;
    config.timeoutIntervalForRequest = 4;
    config.timeoutIntervalForResource = 8;
    config.URLCache = nil;
    config.URLCredentialStorage = nil;
    config.HTTPCookieStorage = nil;
    if (proxy) config.HTTPAdditionalHeaders = @{@"X-Appsim-Proxy":@"fixture-v1"};
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
    if (proxy) {
        // TEST-NET-1 is only used in an absolute URI sent to the local stub.
        // Do not start a task at all without an effective loopback proxy.
        NSDictionary *settings = session.configuration.connectionProxyDictionary;
        if (![settings[@"HTTPEnable"] boolValue] || ![settings[@"HTTPProxy"] isEqual:@"127.0.0.1"] ||
            [settings[@"HTTPPort"] integerValue] != self.port ||
            [config.connectionProxyDictionary[@"HTTPEnable"] boolValue]) {
            [session invalidateAndCancel];
            self.state.text = @"Proxy disabled";
            return;
        }
    }
    self.state.text = @"Running";
    self.failed = NO;
    NSUInteger count = burst ? 70 : 1;
    self.pending = count;
    for (NSUInteger i = 0; i < count; ++i) {
        NSString *url = [NSString stringWithFormat:@"http://%@:%ld/%@/hidden-segment?secret=q%lu",
            proxy ? @"192.0.2.1" : @"127.0.0.1", (long)self.port, action, (unsigned long)i];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
        BOOL ordinary = [action isEqual:@"ordinary"] || burst || proxy;
        if (!ordinary) {
            request.HTTPMethod = @"POST";
            request.HTTPBody = [@"{\"state\":\"pending\",\"secret\":\"hidden-request\"}"
                dataUsingEncoding:NSUTF8StringEncoding];
            [request setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
            [request setValue:@"fixture-v1" forHTTPHeaderField:@"X-Appsim-Preview"];
            [request setValue:@"hidden-header" forHTTPHeaderField:@"X-Diagnostic"];
            if ([action isEqual:@"private"])
                [request setValue:@"synthetic" forHTTPHeaderField:@"X-API-Key"];
        }
        void (^done)(NSData *, NSURLResponse *, NSError *) =
            ^(NSData *data, NSURLResponse *response, NSError *error) {
                NSInteger status = [(NSHTTPURLResponse *)response statusCode];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (error || !data.length || status != ([action isEqual:@"hidden"] ? 422 : 200))
                        self.failed = YES;
                    if (--self.pending == 0)
                        self.state.text = self.failed ? @"Error" : [@"Done " stringByAppendingString:action];
                });
            };
        NSURLSessionDataTask *task = ordinary ?
            [session dataTaskWithURL:request.URL completionHandler:done] :
            [session dataTaskWithRequest:request completionHandler:done];
        [task resume];
    }
    [session finishTasksAndInvalidate];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end
@interface NetworkScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation NetworkScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [NetworkScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface NetworkApp : UIResponder <UIApplicationDelegate>
@end
@implementation NetworkApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(NetworkApp.class));
    }
}
