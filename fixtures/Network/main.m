// The test runner supplies two listener ports in a private bundle copy.
// The unconfigured fixture never opens a socket.
#import <UIKit/UIKit.h>
#include <errno.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

static NSString *socketFailure(int code) {
    if (code == EPERM || code == EACCES) return @"Denied";
    return [NSString stringWithFormat:@"Unexpected socket error %d", code];
}

static NSString *dial(BOOL ipv6, uint16_t port) {
    struct sockaddr_in address4 = {
        .sin_len = sizeof(address4), .sin_family = AF_INET,
        .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)
    };
    struct sockaddr_in6 address6 = {
        .sin6_len = sizeof(address6), .sin6_family = AF_INET6,
        .sin6_port = htons(port), .sin6_addr = IN6ADDR_LOOPBACK_INIT
    };
    int fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return socketFailure(errno);
    const struct sockaddr *address = ipv6 ? (struct sockaddr *)&address6 : (struct sockaddr *)&address4;
    int result = connect(fd, address, address->sa_len);
    int error = errno;
    close(fd);
    return result == 0 ? @"Connected" : socketFailure(error);
}

@interface NetworkScreen : UIViewController <NSURLSessionTaskDelegate>
@property(nonatomic, strong) UILabel *state;
@property(nonatomic, strong) NSArray<NSNumber *> *ports;
@property(nonatomic, strong) NSMutableDictionary<NSString *, UILabel *> *results;
@property(nonatomic) NSUInteger pending;
@end

@implementation NetworkScreen

- (UILabel *)label:(NSString *)identifier row:(NSUInteger)row {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(18, 90 + row * 48, 352, 42)];
    label.accessibilityIdentifier = identifier;
    label.text = identifier;
    label.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:label];
    return label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.state = [self label:@"state" row:0];
    self.state.text = @"Unconfigured";
    NSArray *ports = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FixturePorts"];
    if (![ports isKindOfClass:NSArray.class] || ports.count != 2 || [ports[0] isEqual:ports[1]]) return;
    for (NSNumber *port in ports) {
        if (![port isKindOfClass:NSNumber.class] || port.integerValue < 1 ||
            port.integerValue > UINT16_MAX || port.doubleValue != port.integerValue) return;
    }
    self.ports = ports;
    self.results = [NSMutableDictionary dictionary];
    self.state.text = @"Ready";
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = @"probe";
    button.frame = CGRectMake(18, 540, 342, 54);
    [button setTitle:@"Test local listeners" forState:UIControlStateNormal];
    [button addTarget:self action:@selector(start:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
}

- (void)complete:(NSString *)key result:(NSString *)value {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.results[key].text = value;
        if (--self.pending == 0) self.state.text = @"Finished";
    });
}

- (void)probe:(NSUInteger)index ipv6:(BOOL)ipv6 session:(NSURLSession *)session {
    NSNumber *port = self.ports[index];
    NSString *suffix = [NSString stringWithFormat:@"%d-%lu", ipv6 ? 6 : 4, (unsigned long)index];
    NSString *tcp = [@"tcp-" stringByAppendingString:suffix];
    NSString *http = [@"http-" stringByAppendingString:suffix];
    self.results[tcp] = [self label:tcp row:++self.pending];
    self.results[http] = [self label:http row:++self.pending];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self complete:tcp result:dial(ipv6, port.unsignedShortValue)];
    });
    NSString *host = ipv6 ? @"[::1]" : @"127.0.0.1";
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://%@:%@/%@", host, port, http]];
    [[session dataTaskWithURL:url completionHandler:^(NSData *body, NSURLResponse *reply, NSError *error) {
        NSString *result = @"Invalid response";
        if (error) {
            result = [NSString stringWithFormat:@"HTTP error %ld", (long)error.code];
        } else if ([reply isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)reply).statusCode == 200
                   && [body isEqualToData:[http dataUsingEncoding:NSUTF8StringEncoding]]) {
            result = @"Received";
        }
        [self complete:http result:result];
    }] resume];
}

- (void)start:(UIButton *)button {
    button.enabled = NO;
    self.state.text = @"Running";
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.connectionProxyDictionary = @{@"HTTPEnable":@NO, @"HTTPSEnable":@NO, @"SOCKSEnable":@NO,
        @"ProxyAutoConfigEnable":@NO, @"ProxyAutoDiscoveryEnable":@NO};
    config.waitsForConnectivity = NO;
    config.timeoutIntervalForRequest = 3;
    config.timeoutIntervalForResource = 5;
    config.URLCache = nil;
    config.URLCredentialStorage = nil;
    config.HTTPCookieStorage = nil;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
    for (NSUInteger i = 0; i < self.ports.count; ++i) {
        [self probe:i ipv6:NO session:session];
        if ([[NSBundle.mainBundle objectForInfoDictionaryKey:@"FixtureIPv6"] boolValue])
            [self probe:i ipv6:YES session:session];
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
