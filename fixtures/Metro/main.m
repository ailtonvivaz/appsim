#import <UIKit/UIKit.h>

// The staged arm64 frameworks contain no headers. Limit this sample to the
// public Objective-C surface used by the React Native 0.88 scene delegate.
@interface RCTBundleURLProvider : NSObject
+ (instancetype)sharedSettings;
- (NSURL *)jsBundleURLForBundleRoot:(NSString *)root;
@end
@interface RCTDefaultReactNativeFactoryDelegate : UIResponder
@property(nonatomic, strong) id dependencyProvider;
@end
@interface RCTReactNativeFactory : NSObject
- (instancetype)initWithDelegate:(id)delegate;
- (void)startReactNativeWithModuleName:(NSString *)name inWindow:(UIWindow *)window
                     connectionOptions:(UISceneConnectionOptions *)options;
@end

@interface MetroDelegate : RCTDefaultReactNativeFactoryDelegate
@end
@implementation MetroDelegate
- (NSURL *)bundleURL {
#if DEBUG
    return [RCTBundleURLProvider.sharedSettings jsBundleURLForBundleRoot:@"index"];
#else
    return [NSBundle.mainBundle URLForResource:@"main" withExtension:@"jsbundle"];
#endif
}
- (NSURL *)sourceURLForBridge:(id)bridge { return self.bundleURL; }
- (NSArray *)imageURLLoaderClassNames { return @[]; }
- (NSArray *)imageDataDecoderClassNames { return @[]; }
- (NSArray *)URLRequestHandlerClassNames { return @[]; }
- (NSArray *)unstableModulesRequiringMainQueueSetup { return @[]; }
- (NSDictionary *)thirdPartyFabricComponents { return @{}; }
- (NSDictionary *)moduleProviders { return @{}; }
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) MetroDelegate *delegate;
@property(nonatomic, strong) RCTReactNativeFactory *factory;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.delegate = [MetroDelegate new];
    self.delegate.dependencyProvider = self.delegate;
    self.factory = [[RCTReactNativeFactory alloc] initWithDelegate:self.delegate];
    [self.factory startReactNativeWithModuleName:@"Metro" inWindow:self.window connectionOptions:options];
}
@end

@interface MetroApp : UIResponder <UIApplicationDelegate>
@end
@implementation MetroApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(MetroApp.class));
    }
}
