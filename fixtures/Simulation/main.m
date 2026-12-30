// Owned simulation fixture. Only query access state and the injected location.
// This fixture never requests hardware, accesses a network or opens other apps.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreLocation/CoreLocation.h>

@interface SimulationScreen : UIViewController
@property(nonatomic, strong) UILabel *clip;
@property(nonatomic, strong) UILabel *camera;
@property(nonatomic, strong) UILabel *location;
@property(nonatomic, strong) UILabel *route;
@property(nonatomic, strong) UILabel *traits;
@property(nonatomic, strong) CLLocationManager *manager;
@property(nonatomic) NSInteger links;
@end

@implementation SimulationScreen
- (UILabel *)label:(NSString *)identifier top:(CGFloat)y {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(18, y, 360, 42)];
    label.accessibilityIdentifier = identifier;
    label.text = @"Pending";
    label.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:label];
    return label;
}

- (void)button:(NSString *)identifier title:(NSString *)title top:(CGFloat)y action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = identifier;
    button.frame = CGRectMake(18, y, 332, 54);
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.clip = [self label:@"board" top:108];
    self.camera = [self label:@"camera" top:160];
    self.location = [self label:@"coordinates" top:212];
    self.route = [self label:@"route" top:264];
    self.route.text = @"No links";
    self.traits = [self label:@"traits" top:316];
    [self button:@"read" title:@"Read simulated state" top:388 action:@selector(readState)];
    [self button:@"copy" title:@"Set local text" top:454 action:@selector(copyText)];
}

- (UIPasteboard *)localBoard {
    if (!NSClassFromString(@"AppsimMemoryBoard")) return nil;
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    return [board isKindOfClass:NSClassFromString(@"AppsimMemoryBoard")] ? board : nil;
}

- (void)readState {
    UIPasteboard *board = [self localBoard];
    if (!board) {
        self.clip.text = @"Unavailable";
        return;
    }
    self.clip.text = [board.string isEqual:@"client-🍊"] ? @"From client"
                     : [board.string isEqual:@"from-app"] ? @"From app"
                     : board.hasStrings ? @"Other text" : @"Empty";
    self.camera.text = @([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]).stringValue;
    if (!self.manager) self.manager = [CLLocationManager new];
    CLLocation *location = self.manager.location;
    self.location.text = location ? [NSString stringWithFormat:@"%.4f %.4f", location.coordinate.latitude,
                                    location.coordinate.longitude] : @"Unavailable";
    NSString *style = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? @"dark" : @"light";
    self.traits.text = [NSString stringWithFormat:@"%@ %@", style, self.traitCollection.preferredContentSizeCategory];
}

- (void)copyText {
    [self localBoard].items = @[@{@"public.utf8-plain-text":@"from-app"}];
}

- (void)acceptURL:(NSURL *)url {
    self.links++;
    BOOL expected = [url.scheme isEqual:@"appsim-test"] && [url.host isEqual:@"local"]
                    && [url.path isEqual:@"/show"];
    self.route.text = [NSString stringWithFormat:@"%@ %ld", expected ? @"Received" : @"Unexpected",
                       (long)self.links];
}
@end

@interface SimulationScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation SimulationScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [SimulationScreen new];
    [self.window makeKeyAndVisible];
}

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)contexts {
    SimulationScreen *screen = (SimulationScreen *)self.window.rootViewController;
    [screen acceptURL:contexts.anyObject.URL];
}
@end

@interface SimulationApp : UIResponder <UIApplicationDelegate>
@end
@implementation SimulationApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(SimulationApp.class));
    }
}
