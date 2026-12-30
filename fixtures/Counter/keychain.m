#import <UIKit/UIKit.h>
#import <Security/Security.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

// This fixture must never fall through to an account on the host. Verify the
// actual imported entry points before presenting any storage controls.
static BOOL simulatedStorage(void) {
    const char *image = getenv("APPSIM_AGENT");
    const char *base = getenv("APPSIM_DIR");
    if (!image || !base || !getenv("APPSIM_SOCK")) return NO;
    if (![@(image) isEqualToString:[@(base) stringByAppendingPathComponent:@"bin/agent.dylib"]]) return NO;
    const void *functions[] = { (const void *)SecItemAdd, (const void *)SecItemUpdate,
        (const void *)SecItemDelete, (const void *)SecItemCopyMatching, (const void *)SecKeyCreateRandomKey };
    for (size_t i = 0; i < sizeof(functions) / sizeof(functions[0]); ++i) {
        Dl_info origin;
        if (!dladdr(functions[i], &origin) || !origin.dli_fname || strcmp(image, origin.dli_fname)) return NO;
    }
    return YES;
}

static NSData *bytes(NSString *text) {
    return [text dataUsingEncoding:NSUTF8StringEncoding];
}

static NSString *marker(CFTypeRef result) {
    if (!result || CFGetTypeID(result) != CFDataGetTypeID()) return @"unexpected";
    NSData *data = (__bridge NSData *)result;
    if ([data isEqualToData:bytes(@"fixture-marker-A")]) return @"first";
    if ([data isEqualToData:bytes(@"fixture-marker-B")]) return @"updated";
    return @"unexpected";
}

// Compare public representations inside the disposable app. Neither the
// generated key nor its public representation is returned to the client.
static NSString *checkKey(SecKeyRef key, BOOL remember) {
    if (!key || CFGetTypeID(key) != SecKeyGetTypeID()) return @"unexpected";
    SecKeyRef publicKey = SecKeyCopyPublicKey(key);
    if (!publicKey) return @"unexpected";
    NSData *publicData = CFBridgingRelease(SecKeyCopyExternalRepresentation(publicKey, NULL));
    CFRelease(publicKey);
    if (!publicData.length) return @"unexpected";
    NSString *path = [@(getenv("APPSIM_DIR")) stringByAppendingPathComponent:@"home/Documents/public-marker"];
    if (remember) return [publicData writeToFile:path atomically:YES] ? @"created" : @"unexpected";
    return [publicData isEqualToData:[NSData dataWithContentsOfFile:path]] ? @"matched" : @"unexpected";
}

static OSStatus createKey(NSString **detail) {
    NSDictionary *attributes = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrKeySizeInBits: @256,
        (__bridge id)kSecPrivateKeyAttrs: @{
            (__bridge id)kSecAttrIsPermanent: @YES,
            (__bridge id)kSecAttrApplicationTag: bytes(@"org.appsim.fixture.synthetic-key")
        }
    };
    CFErrorRef error = NULL;
    SecKeyRef key = SecKeyCreateRandomKey((__bridge CFDictionaryRef)attributes, &error);
    OSStatus status = errSecParam;
    if (key && !error) {
        status = errSecSuccess;
        *detail = checkKey(key, YES);
    } else if (!key && error && CFEqual(CFErrorGetDomain(error), kCFErrorDomainOSStatus)) {
        status = (OSStatus)CFErrorGetCode(error);
    } else {
        *detail = @"unexpected";
    }
    if (key) CFRelease(key);
    if (error) CFRelease(error);
    return status;
}

static OSStatus perform(NSString *operation, NSString **detail) {
    *detail = @"none";
    if ([operation isEqual:@"create-key"]) return createKey(detail);
    NSMutableDictionary *query = [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"org.appsim.fixture.storage",
        (__bridge id)kSecAttrAccount: @"synthetic"
    } mutableCopy];
    if ([operation isEqual:@"update"]) {
        NSDictionary *patch = @{(__bridge id)kSecValueData: bytes(@"fixture-marker-B")};
        return SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)patch);
    }
    if ([operation isEqual:@"delete"]) return SecItemDelete((__bridge CFDictionaryRef)query);

    // Prepopulate the out parameter to detect a failure that leaves stale data.
    CFTypeRef output = kCFNull;
    OSStatus status;
    BOOL key = [operation isEqual:@"read-key"];
    if (key) {
        NSDictionary *lookup = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassKey,
            (__bridge id)kSecAttrApplicationTag: bytes(@"org.appsim.fixture.synthetic-key"),
            (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
            (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPrivate,
            (__bridge id)kSecReturnRef: @YES
        };
        status = SecItemCopyMatching((__bridge CFDictionaryRef)lookup, &output);
    } else {
        query[(__bridge id)kSecReturnData] = @YES;
        if ([operation isEqual:@"add"]) {
            query[(__bridge id)kSecValueData] = bytes(@"fixture-marker-A");
            status = SecItemAdd((__bridge CFDictionaryRef)query, &output);
        } else {
            status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &output);
        }
    }
    if (status == errSecSuccess) *detail = key ? checkKey((SecKeyRef)output, NO) : marker(output);
    else if (output) *detail = @"unexpected";
    if (output && output != kCFNull) CFRelease(output);
    return status;
}

@interface KeychainScreen : UIViewController
@end
@implementation KeychainScreen {
    UILabel *_receipt;
    NSInteger _count;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _receipt = [[UILabel alloc] initWithFrame:CGRectMake(24, 90, 320, 40)];
    _receipt.accessibilityIdentifier = @"receipt";
    _receipt.text = @"simulation unavailable";
    [self.view addSubview:_receipt];
    if (!simulatedStorage()) return;
    _receipt.text = @"ready";
    CGFloat y = 144;
    for (NSString *name in @[@"add", @"read", @"update", @"delete", @"create-key", @"read-key"]) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(24, y, 320, 48);
        button.accessibilityIdentifier = name;
        [button setTitle:[name stringByReplacingOccurrencesOfString:@"-" withString:@" "].capitalizedString
                forState:UIControlStateNormal];
        [button addTarget:self action:@selector(run:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
        y += 58;
    }
}

- (void)run:(UIButton *)button {
    NSString *operation = button.accessibilityIdentifier;
    NSString *detail;
    OSStatus status = perform(operation, &detail);
    _receipt.text = [NSString stringWithFormat:@"%@ %ld %d %@", operation, (long)++_count, (int)status, detail];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [KeychainScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface KeychainApp : UIResponder <UIApplicationDelegate>
@end
@implementation KeychainApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(KeychainApp.class));
    }
}
