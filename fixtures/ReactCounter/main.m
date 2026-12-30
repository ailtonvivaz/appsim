#import <UIKit/UIKit.h>
#import <React_RCTAppDelegate/RCTDefaultReactNativeFactoryDelegate.h>

@interface CounterDelegate : RCTDefaultReactNativeFactoryDelegate <RCTDependencyProvider>
@end
@implementation CounterDelegate
- (NSURL *)bundleURL { return [NSBundle.mainBundle URLForResource:@"counter" withExtension:@"jsbundle"]; }
- (NSURL *)sourceURLForBridge:(RCTBridge *)bridge { return self.bundleURL; }
- (NSArray *)imageURLLoaderClassNames { return @[]; }
- (NSArray *)imageDataDecoderClassNames { return @[]; }
- (NSArray *)URLRequestHandlerClassNames { return @[]; }
- (NSArray *)unstableModulesRequiringMainQueueSetup { return @[]; }
- (NSDictionary *)thirdPartyFabricComponents { return @{}; }
- (NSDictionary *)moduleProviders { return @{}; }
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) CounterDelegate *delegate;
@property(nonatomic, strong) RCTReactNativeFactory *factory;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.delegate = [CounterDelegate new];
    self.delegate.dependencyProvider = self.delegate;
    self.factory = [[RCTReactNativeFactory alloc] initWithDelegate:self.delegate];
    [self.factory startReactNativeWithModuleName:@"Counter" inWindow:self.window connectionOptions:options];
}
@end

@interface CounterApp : UIResponder <UIApplicationDelegate>
@end
@implementation CounterApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(CounterApp.class));
    }
}
