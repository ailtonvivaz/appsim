// Synthetic output only. The app uses normal stream APIs with no agent imports.
#import <UIKit/UIKit.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static BOOL sendBytes(int fd, const char *bytes, size_t count) {
    return write(fd, bytes, count) == (ssize_t)count;
}

static BOOL paddedLine(size_t length) {
    char bytes[1026];
    const char prefix[] = "APPSIM fault console-private-canary";
    memset(bytes, 'x', length);
    memcpy(bytes, prefix, sizeof prefix - 1);
    bytes[length] = '\n';
    return sendBytes(STDOUT_FILENO, bytes, length + 1);
}

static BOOL emit(void) {
    // Include an empty line, CRLF, unmarked output, unknown codes, a valid
    // code followed by a payload and a NUL that must not end a public token.
    static const char output[] =
        "APPSIM debug sample\n\n"
        "APPSIM info action\r\n"
        "console-private-canary on stdout\n"
        "APPSIM warning warning\n"
        "APPSIM error failure console-private-canary\n"
        "APPSIM warning failure\0console-private-canary\n"
        "APPSIM fault console-private-canary\n"
        "APPSIM error failure\n";
    static const char errors[] =
        "APPSIM debug ready\n"
        "console-private-canary on stderr\n"
        "APPSIM fault failure\n";
    static const char end[] = "APPSIM fault action\n";
    return sendBytes(STDOUT_FILENO, output, sizeof output - 1) &&
           paddedLine(1024) && paddedLine(1025) &&
           sendBytes(STDOUT_FILENO, end, sizeof end - 1) &&
           sendBytes(STDERR_FILENO, errors, sizeof errors - 1);
}

static unsigned burst(void) {
    // Stay within PIPE_BUF so each successful write contributes a known
    // number of complete lines. Never retry a full pipe on the UI thread.
    static const char line[] = "APPSIM fault sample\n";
    enum { Width = sizeof line - 1, Batch = 16 };
    char bytes[Batch * Width];
    _Static_assert(sizeof bytes <= PIPE_BUF, "an atomic batch must fit in a pipe");
    for (int i = 0; i < Batch; ++i) memcpy(bytes + i * Width, line, Width);
    unsigned sent = 0;
    for (int i = 0; i < 4096; ++i) {
        if (sendBytes(STDOUT_FILENO, bytes, sizeof bytes)) sent += Batch;
    }
    return sent;
}

@interface ConsoleScreen : UIViewController
@property(nonatomic, strong) UILabel *state;
@property(nonatomic) BOOL pending;
@end

@implementation ConsoleScreen
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.state = [[UILabel alloc] initWithFrame:CGRectMake(24, 100, 320, 44)];
    self.state.accessibilityIdentifier = @"state";
    self.state.text = @"Ready";
    [self.view addSubview:self.state];
    [self addButton:@"emit" title:@"Emit messages" top:160 action:@selector(emitMessages)];
    [self addButton:@"burst" title:@"Send a burst" top:220 action:@selector(sendBurst)];
    [self addButton:@"split" title:@"Write half a line" top:280 action:@selector(splitLine)];
}

- (void)addButton:(NSString *)name title:(NSString *)title top:(CGFloat)y action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = CGRectMake(24, y, 320, 48);
    button.accessibilityIdentifier = name;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
}

- (void)emitMessages {
    self.state.text = emit() ? @"Emitted" : @"Write failed";
}

- (void)sendBurst {
    self.state.text = [NSString stringWithFormat:@"Sent %u", burst()];
}

- (void)splitLine {
    const char *segment = self.pending ? "ion\r\n" : "APPSIM fault ready\nAPPSIM fault act";
    if (sendBytes(STDOUT_FILENO, segment, strlen(segment))) {
        self.pending = !self.pending;
        self.state.text = self.pending ? @"Partial" : @"Completed";
    } else {
        self.state.text = @"Write failed";
    }
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [ConsoleScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface ConsoleApp : UIResponder <UIApplicationDelegate>
@end
@implementation ConsoleApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        puts("APPSIM info ready");
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ConsoleApp.class));
    }
}
