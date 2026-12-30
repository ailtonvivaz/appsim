#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

// Entirely local documents. A second WebView provides an unsupported origin
// to exercise partial results alongside an inspectable main document.
static NSString *const content =
    @"<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'>"
    @"<style>"
    @"html,body { margin:0; padding:0; width:100%; height:100%; font:16px sans-serif; }"
    @"body > * { position:absolute; left:20px; width:220px; margin:0; box-sizing:border-box; }"
    @"body:not(.form) > .field, body.form > :not(.field) { display:none; }"
    @"a { background:#1847cc; color:white; text-align:center; line-height:32px; }"
    @"button { appearance:none; background:#1847cc; border:0; color:white; }"
    @"button.done { background:#078335; }"
    @"#web-next { background:#888; }"
    @"h2:target + #web-next { background:#1847cc; }"
    @"h2:target + #web-next.done { background:#078335; }"
    @"</style>"
    @"<h2 id='web-title' style='top:8px'>Local content</h2>"
    @"<button id='web-go' style='top:48px; width:150px; height:52px' "
    @"onclick=\"this.textContent=this.classList.contains('done')?'Repeated':'Completed';"
    @"this.classList.add('done')\">Continue</button>"
    @"<button id='web-fields' style='top:48px;left:184px;width:136px;height:52px' "
    @"onclick=\"document.body.classList.add('form')\">Fields</button>"
    @"<input id='web-secret' type='password' style='top:112px;height:30px' "
    @"value='fixture-password-canary' aria-label='fixture-field-canary'>"
    @"<input id='web-name' style='top:150px;height:30px' value='fixture-value-canary'>"
    @"<a id='web-link' style='top:186px' href='#?token=fixture-query-canary'>Link</a>"
    @"<p id='web-hidden' style='top:222px; display:none'>fixture-hidden-canary</p>"
    @"<p id='web-ignored' aria-hidden='true' style='top:222px'>fixture-ignored-canary</p>"
    @"<p id='web-editable' contenteditable='true' style='top:252px'>fixture-editable-canary</p>"
    @"<iframe sandbox style='top:286px;height:52px' srcdoc='<p>fixture-frame-canary</p>'></iframe>"
    // A same-document fragment jump moves the viewport by 700 CSS pixels.
    // The destination button turns blue only after the anchor becomes :target.
    @"<h2 id='?token=fixture-query-canary' data-testid='web-destination' "
    @"style='top:700px;width:300px'>Local destination</h2>"
    @"<button id='web-next' style='top:820px;left:112px;width:194px;height:54px' "
    @"onclick=\"this.textContent=this.classList.contains('done')?'Repeated':'Opened';"
    @"this.classList.add('done')\">Open detail</button>"
    @"<p id='web-below' style='top:1320px'>fixture-below-canary</p>"
    // This screen has a visible public heading and button around the fields.
    // An isolated-world reader can still see nested text unless it prunes it.
    @"<h2 class='field' id='web-form-title' style='top:8px'>Form summary</h2>"
    @"<div class='field' id='web-compound' role='textbox' aria-readonly='true' "
    @"style='top:52px;height:76px;width:300px;background:#1847cc;color:white'>"
    @"<p style='margin:0;line-height:34px'>fixture-composite-canary</p>"
    @"<span data-testid='fixture-node-canary' aria-label='fixture-aria-canary'>"
    @"fixture-nested-canary</span></div>"
    @"<output class='field' data-testid='web-output' "
    @"style='top:146px;width:300px;line-height:36px;background:#078335;color:white'>"
    @"fixture-output-canary</output>"
    @"<button class='field' id='web-back' style='top:212px;height:52px' "
    @"onclick=\"document.body.classList.remove('form')\">Back</button>"
    @"<script>"
    // A page-world override must never be used by the agent.
    @"window.getComputedStyle=()=>{throw Error('fixture-page-canary')};"
    @"</script>";

@interface DocumentView : UIViewController <WKNavigationDelegate>
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, weak) WKWebView *primary;
@property (nonatomic) NSUInteger loaded;
@end

@implementation DocumentView
- (WKWebView *)documentAt:(CGRect)frame {
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    WKWebView *view = [[WKWebView alloc] initWithFrame:frame configuration:config];
    view.navigationDelegate = self;
    view.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:view];
    return view;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.whiteColor;
    self.status = [[UILabel alloc] initWithFrame:CGRectMake(24, 80, 300, 50)];
    self.status.accessibilityIdentifier = @"web-status";
    self.status.text = @"Loading";
    [self.view addSubview:self.status];
    WKWebView *first = [self documentAt:CGRectMake(24, 150, 340, 360)];
    self.primary = first;
    // The resource-policy test supplies a listener in a disposable copy.
    NSNumber *port = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FixtureWebPort"];
    if ([port isKindOfClass:NSNumber.class] && port.integerValue > 0 && port.integerValue <= 65535) {
        [first.configuration.userContentController removeAllContentRuleLists];
        NSString *url = [NSString stringWithFormat:@"http://127.0.0.1:%ld/start", (long)port.integerValue];
        [first loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:url]]];
    } else {
        [first loadHTMLString:content baseURL:nil];
    }
    WKWebView *second = [self documentAt:CGRectMake(24, 550, 340, 100)];
    NSURL *unsupported = [NSURL URLWithString:@"data:text/html,%3Cp%3Efixture-origin-canary%3C/p%3E"];
    [second loadRequest:[NSURLRequest requestWithURL:unsupported]];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    if (++self.loaded == 2 && [self.status.text isEqualToString:@"Loading"]) {
        self.status.text = @"Ready";
    }
}

// Report a real delegate callback independently of the engine's DOM reader.
// A missing snapshot can also mean a slow page or an unsupported origin.
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (webView == self.primary) self.status.text = @"Terminated";
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [DocumentView new];
    [self.window makeKeyAndVisible];
}
@end

@interface WebFixtureApp : UIResponder <UIApplicationDelegate>
@end
@implementation WebFixtureApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(WebFixtureApp.class));
    }
}
