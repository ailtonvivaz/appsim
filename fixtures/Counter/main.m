#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import <AVFoundation/AVFoundation.h>
#include <signal.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

static NSString *mode(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"FixtureMode"];
}

static void stall(void) {
    dispatch_semaphore_wait(dispatch_semaphore_create(0), DISPATCH_TIME_FOREVER);
}

// Probe only files explicitly seeded by the isolated test harness. A file
// descriptor proves access without reading or changing its contents.
static BOOL denied(NSString *path, int flags) {
    int fd = open(path.fileSystemRepresentation, flags | O_NOFOLLOW);
    if (fd < 0) return errno == EACCES || errno == EPERM;
    close(fd);
    return NO;
}

static NSString *probe(void) {
    NSString *base = @(getenv("APPSIM_DIR") ?: "");
    if (base.length == 0) return @"missing base";
    NSString *instances = base.stringByDeletingLastPathComponent;
    NSString *root = instances.stringByDeletingLastPathComponent;
    NSString *sibling = [instances stringByAppendingPathComponent:@"test-sibling/home/sentinel"];
    NSString *sentinel = [root stringByAppendingPathComponent:@"test-sentinel"];
    BOOL files = denied(sentinel, O_RDONLY) && denied(sentinel, O_WRONLY)
        && denied(sibling, O_RDONLY) && denied(sibling, O_WRONLY)
        && denied([root stringByAppendingPathComponent:@"registry.sqlite"], O_RDONLY);
    // A permitted child runs only our immediate exit mode, then is reaped.
    int (*start)(pid_t *, const char *, const posix_spawn_file_actions_t *,
        const posix_spawnattr_t *, char *const[], char *const[]) = dlsym(RTLD_DEFAULT,"posix_spawn");
    if (!start) return @"spawn unavailable";
    char *app = (char *)NSBundle.mainBundle.executablePath.fileSystemRepresentation;
    char *argv[] = {app, "--probe-child", NULL};
    char *env[] = {NULL};
    pid_t child = 0;
    int result = start(&child,app,NULL,NULL,argv,env);
    if (!result) waitpid(child,NULL,0);
    return [NSString stringWithFormat:@"files %@ child %d", files ? @"denied" : @"unexpected", result];
}

static NSDictionary *keyQuery(void) {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"org.appsim.fixture",
             (__bridge id)kSecAttrAccount: @"counter"};
}

@interface DrawingMarker : UIView
@property(nonatomic) NSInteger paints;
@end
@implementation DrawingMarker
- (void)drawRect:(CGRect)rect {
    self.paints++;
    [UIColor.redColor setFill];
    UIRectFill(rect);
}
@end

@interface CounterView : UIViewController
@property(nonatomic) NSInteger count;
@property(nonatomic, strong) UILabel *value;
@property(nonatomic, strong) UIView *marker;
@property(nonatomic, strong) UILabel *stored;
@property(nonatomic, strong) NSTimer *timer;
@end

@implementation CounterView
- (UIButton *)button:(NSString *)identifier title:(NSString *)title y:(CGFloat)y action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = CGRectMake(24, y, 260, 44);
    button.accessibilityIdentifier = identifier;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.whiteColor;
    Class markerClass = [mode() isEqual:@"drawing"] ? DrawingMarker.class : UIView.class;
    self.marker = [[markerClass alloc] initWithFrame:CGRectMake(36, 86, 64, 64)];
    self.marker.isAccessibilityElement = YES;
    self.marker.accessibilityIdentifier = @"marker";
    self.marker.accessibilityLabel = @"Marker";
    self.marker.backgroundColor = UIColor.redColor;
    [self.view addSubview:self.marker];
    self.value = [[UILabel alloc] initWithFrame:CGRectMake(124, 86, 120, 64)];
    self.value.accessibilityIdentifier = @"count";
    self.value.textColor = UIColor.blackColor;
    self.value.text = @"0";
    [self.view addSubview:self.value];
    [self button:@"increment" title:@"Increment" y:162 action:@selector(increment)];
    [self button:@"inert" title:@"No effect" y:210 action:@selector(inert)];
    [self button:@"disabled" title:@"Disabled" y:258 action:@selector(increment)].enabled = NO;
    [self button:@"save" title:@"Save" y:306 action:@selector(save)];
    self.stored = [[UILabel alloc] initWithFrame:CGRectMake(24, 354, 300, 36)];
    self.stored.accessibilityIdentifier = @"stored";
    self.stored.textColor = UIColor.blackColor;
    [self.view addSubview:self.stored];
    [self showStored];
    if ([mode() isEqual:@"probe"]) {
        self.stored.text = probe();
        // Only query the simulated status. Never request access or open hardware.
        self.value.text = @([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]).stringValue;
    }
#ifdef FIXTURE_REDACTION
    self.stored.text = getenv("COUNTER_TEST_PRIVATE") ? @"unexpected environment" : @"clean";
#endif
    [self button:@"stall" title:@"Block UI" y:402 action:@selector(block)];
    [self button:@"exit" title:@"Exit" y:450 action:@selector(endRun)];
    UITextField *password = [[UITextField alloc] initWithFrame:CGRectMake(24, 502, 260, 44)];
    password.accessibilityIdentifier = @"password";
    password.secureTextEntry = YES;
    password.text = @"fixture-password";
    [self.view addSubview:password];
    [self button:@"covered" title:@"Covered" y:560 action:@selector(increment)];
    UIView *overlay = [[UIView alloc] initWithFrame:CGRectMake(0, 552, 380, 450)];
    overlay.backgroundColor = UIColor.lightGrayColor;
    [self.view addSubview:overlay];
    if ([mode() isEqual:@"drawing"]) {
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        link.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
        [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    if ([mode() isEqual:@"animated"]) {
        self.timer = [NSTimer scheduledTimerWithTimeInterval:0.08 target:self
            selector:@selector(increment) userInfo:nil repeats:YES];
    }
}

- (void)tick:(CADisplayLink *)link {
    DrawingMarker *marker = (DrawingMarker *)self.marker;
    self.count++;
    if (self.count % 3) [marker setNeedsDisplayInRect:marker.bounds];
    else [marker setNeedsDisplay];
    self.value.text = [NSString stringWithFormat:@"%ld %ld %ld", (long)self.count,
        (long)marker.paints, (long)self.view.window.screen.maximumFramesPerSecond];
}

- (void)increment {
#ifdef FIXTURE_REDACTION
    @throw [NSException exceptionWithName:@"SyntheticFixtureError"
                                   reason:@"fixture-error-canary" userInfo:nil];
#endif
    if ([mode() isEqual:@"exit-on-tap"]) _exit(24);
    if ([mode() isEqual:@"inert"]) return;
    self.count++;
    self.value.text = @(self.count).stringValue;
    self.marker.backgroundColor = self.count == 1 ? UIColor.greenColor : UIColor.blueColor;
}

- (void)inert {}
- (void)block { stall(); }
- (void)endRun { _exit(0); }

- (void)save {
    [NSUserDefaults.standardUserDefaults setInteger:self.count forKey:@"saved"];
    [NSUserDefaults.standardUserDefaults synchronize];
    NSMutableDictionary *item = keyQuery().mutableCopy;
    SecItemDelete((__bridge CFDictionaryRef)item);
    item[(__bridge id)kSecValueData] = [self.value.text dataUsingEncoding:NSUTF8StringEncoding];
    SecItemAdd((__bridge CFDictionaryRef)item, NULL);
    [self showStored];
}

- (void)showStored {
    NSMutableDictionary *query = keyQuery().mutableCopy;
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    NSString *secret = status == errSecSuccess ?
        [[NSString alloc] initWithData:CFBridgingRelease(result) encoding:NSUTF8StringEncoding] : @"empty";
    self.stored.text = [NSString stringWithFormat:@"preferences %ld key %@",
        (long)[NSUserDefaults.standardUserDefaults integerForKey:@"saved"], secret];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    if ([mode() isEqual:@"exit-on-start"]) _exit(23);
    // This fixture targets only itself. A signal alone must never be
    // classified as enforcement by the parent or a specific system cause.
    if ([mode() isEqual:@"signal-on-start"]) raise(SIGKILL);
    if ([mode() isEqual:@"no-surface"]) return;
    void (^show)(void) = ^{
        self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
        self.window.rootViewController = [CounterView new];
        [self.window makeKeyAndVisible];
    };
    if ([mode() isEqual:@"delayed"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), show);
    } else {
        show();
    }
}
@end

@interface CounterApp : UIResponder <UIApplicationDelegate>
@end
@implementation CounterApp
@end

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1],"--probe-child")) return 0;
    @autoreleasepool {
        // Block before UIKit can service a single main-queue probe. Waiting
        // for scene connection lets a slow startup alternate between an
        // unresponsive queue and a legitimate "no surface" observation.
        if ([mode() isEqual:@"stall-on-start"]) stall();
        if ([mode() isEqual:@"ignore-stop"]) signal(SIGTERM, SIG_IGN);
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(CounterApp.class));
    }
}
