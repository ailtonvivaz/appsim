#import "simulation.h"
#import "location.h"
#import "permission_store.h"
#import "permission_requests.h"
#import "initial_url.h"
#import "phone_keyboard.h"
#import "display_accessibility.h"
#import "phone_fidelity.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <math.h>

extern NSDictionary *look_info(void);
extern NSString *look_set(NSString *key, NSString *value);

const NSUInteger AppsimClipboardLimit = 8192;
static const NSUInteger kLinkLimit = 2048;

static BOOL boundedString(id value, NSUInteger limit) {
    return [value isKindOfClass:NSString.class] && [value canBeConvertedToEncoding:NSUTF8StringEncoding]
        && [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= limit;
}

// The app and controller share a process-local board. It has no URL, disk
// backing, pasteboard server connection or reference to the host's clipboard.
// Export text only. Explicit named app boards are local to this generation too.
@interface AppsimMemoryBoard : UIPasteboard {
    NSString *_boardName;
    NSArray<NSDictionary *> *_entries;
    NSArray<NSItemProvider *> *_providers;
    NSDate *_expiration;
    NSInteger _changes;
}
+ (instancetype)boardNamed:(NSString *)name;
@end

static NSString *itemType(id object) {
    if ([object isKindOfClass:NSString.class]) return @"public.utf8-plain-text";
    if ([object isKindOfClass:NSURL.class]) return @"public.url";
    if ([object isKindOfClass:UIImage.class]) return @"public.image";
    if ([object isKindOfClass:UIColor.class]) return @"com.apple.uikit.color";
    return nil;
}

static NSString *itemText(NSDictionary *item) {
    for (NSString *type in @[@"public.utf8-plain-text", @"public.plain-text", @"public.text",
                             @"public.utf16-external-plain-text", UIPasteboardTypeAutomatic]) {
        id value = item[type];
        if ([value isKindOfClass:NSString.class]) return value;
        if ([value isKindOfClass:NSAttributedString.class]) return [value string];
        if ([value isKindOfClass:NSData.class]) {
            NSStringEncoding encoding = [type hasPrefix:@"public.utf16"] ? NSUTF16StringEncoding : NSUTF8StringEncoding;
            return [[NSString alloc] initWithData:value encoding:encoding];
        }
    }
    return nil;
}

@implementation AppsimMemoryBoard

+ (instancetype)boardNamed:(NSString *)name {
    // UIPasteboard's factory methods create host-backed storage. Allocate
    // only the simulated object and initialize its own in-memory fields.
    AppsimMemoryBoard *result = class_createInstance(self, 0);
    result->_boardName = [name copy];
    result->_entries = @[];
    return result;
}

- (UIPasteboardName)name { return _boardName; }
- (BOOL)isPersistent { return NO; }
- (void)setPersistent:(BOOL)value {}

- (void)expireIfNeeded {
    if (_expiration && _expiration.timeIntervalSinceNow <= 0) {
        _entries = @[];
        _providers = nil;
        _expiration = nil;
        _changes++;
    }
}

- (NSInteger)changeCount {
    @synchronized (self) { [self expireIfNeeded]; return _changes; }
}

- (NSArray *)items {
    @synchronized (self) { [self expireIfNeeded]; return _entries; }
}

- (void)replaceItems:(NSArray *)items providers:(NSArray *)providers expiration:(NSDate *)expiry {
    NSDictionary *changes;
    @synchronized (self) {
        NSArray *removed = _entries.firstObject.allKeys ?: @[];
        _entries = [[NSArray alloc] initWithArray:items ?: @[] copyItems:YES];
        _providers = [providers copy];
        _expiration = [expiry copy];
        _changes++;
        changes = @{UIPasteboardChangedTypesAddedKey: _entries.firstObject.allKeys ?: @[],
                    UIPasteboardChangedTypesRemovedKey: removed};
    }
    [NSNotificationCenter.defaultCenter postNotificationName:UIPasteboardChangedNotification
                                                      object:self userInfo:changes];
}

- (void)setItems:(NSArray *)items {
    [self replaceItems:items providers:nil expiration:nil];
}

- (void)setItems:(NSArray *)items options:(NSDictionary *)options {
    [self replaceItems:items providers:nil expiration:options[UIPasteboardOptionExpirationDate]];
}

- (void)addItems:(NSArray *)items {
    self.items = [self.items arrayByAddingObjectsFromArray:items];
}

- (NSInteger)numberOfItems { return self.items.count; }

- (NSArray *)pasteboardTypes { return self.items.firstObject.allKeys ?: @[]; }

- (NSArray *)selectedItems:(NSIndexSet *)indices {
    NSArray *items = self.items;
    if (!indices) return items;
    NSMutableArray *result = [NSMutableArray array];
    [items enumerateObjectsUsingBlock:^(id item, NSUInteger index, BOOL *stop) {
        if ([indices containsIndex:index]) [result addObject:item];
    }];
    return result;
}

- (NSArray *)pasteboardTypesForItemSet:(NSIndexSet *)indices {
    NSMutableArray *types = [NSMutableArray array];
    for (NSDictionary *item in [self selectedItems:indices]) [types addObject:item.allKeys];
    return types;
}

- (NSIndexSet *)itemSetWithPasteboardTypes:(NSArray *)types {
    return [self.items indexesOfObjectsPassingTest:^BOOL(NSDictionary *item, NSUInteger index, BOOL *stop) {
        for (NSString *type in types) if (item[type]) return YES;
        return NO;
    }];
}

- (BOOL)containsPasteboardTypes:(NSArray *)types inItemSet:(NSIndexSet *)indices {
    for (NSDictionary *item in [self selectedItems:indices])
        for (NSString *type in types) if (item[type]) return YES;
    return NO;
}

- (BOOL)containsPasteboardTypes:(NSArray *)types {
    return [self containsPasteboardTypes:types inItemSet:[NSIndexSet indexSetWithIndex:0]];
}

- (id)valueForPasteboardType:(NSString *)type { return self.items.firstObject[type]; }
- (NSData *)dataForPasteboardType:(NSString *)type {
    return [self dataForPasteboardType:type inItemSet:[NSIndexSet indexSetWithIndex:0]].firstObject;
}

- (NSArray *)valuesForPasteboardType:(NSString *)type inItemSet:(NSIndexSet *)indices {
    NSMutableArray *values = [NSMutableArray array];
    for (NSDictionary *item in [self selectedItems:indices]) if (item[type]) [values addObject:item[type]];
    return values;
}

- (NSArray *)dataForPasteboardType:(NSString *)type inItemSet:(NSIndexSet *)indices {
    NSMutableArray *data = [NSMutableArray array];
    for (id value in [self valuesForPasteboardType:type inItemSet:indices]) {
        if ([value isKindOfClass:NSData.class]) [data addObject:value];
        if ([value isKindOfClass:NSString.class]) [data addObject:[value dataUsingEncoding:NSUTF8StringEncoding]];
    }
    return data;
}

- (void)setValue:(id)value forPasteboardType:(NSString *)type {
    self.items = value ? @[@{type:value}] : @[];
}

- (void)setData:(NSData *)data forPasteboardType:(NSString *)type {
    [self setValue:data forPasteboardType:type];
}

- (void)setObjects:(NSArray *)objects localOnly:(BOOL)localOnly expirationDate:(NSDate *)expiry {
    NSMutableArray *items = [NSMutableArray array];
    for (id object in objects) {
        NSString *type = itemType(object);
        if (type) [items addObject:@{type:[object copy]}];
    }
    [self replaceItems:items providers:nil expiration:expiry];
}

- (void)setObjects:(NSArray *)objects localOnly:(BOOL)localOnly expirationDate:(NSDate *)expiry
         concealed:(BOOL)concealed {
    [self setObjects:objects localOnly:YES expirationDate:expiry];
}

- (void)setObjects:(NSArray *)objects { [self setObjects:objects localOnly:YES expirationDate:nil]; }

- (NSArray *)itemProviders {
    @synchronized (self) {
        [self expireIfNeeded];
        if (_providers) return _providers;
    }
    NSMutableArray *providers = [NSMutableArray array];
    for (NSString *string in self.strings) [providers addObject:[[NSItemProvider alloc] initWithObject:string]];
    return providers;
}

- (void)setItemProviders:(NSArray *)providers localOnly:(BOOL)localOnly expirationDate:(NSDate *)expiry {
    [self replaceItems:@[] providers:providers expiration:expiry];
}

- (void)setItemProviders:(NSArray *)providers localOnly:(BOOL)localOnly expirationDate:(NSDate *)expiry
               concealed:(BOOL)concealed {
    [self setItemProviders:providers localOnly:YES expirationDate:expiry];
}

- (void)setItemProviders:(NSArray *)providers { [self setItemProviders:providers localOnly:YES expirationDate:nil]; }
- (NSString *)string { return itemText(self.items.firstObject); }
- (void)setString:(NSString *)string { self.strings = string ? @[[string copy]] : nil; }
- (NSArray *)strings {
    NSMutableArray *strings = [NSMutableArray array];
    for (NSDictionary *item in self.items) {
        NSString *value = itemText(item);
        if (value) [strings addObject:value];
    }
    return strings.count ? strings : nil;
}

- (void)setStrings:(NSArray *)strings { [self setObjects:strings ?: @[]]; }
- (BOOL)hasStrings { return self.strings.count > 0; }

- (NSURL *)URL { return self.URLs.firstObject; }
- (void)setURL:(NSURL *)url { self.URLs = url ? @[url] : nil; }
- (NSArray *)URLs { return [self valuesForPasteboardType:@"public.url" inItemSet:nil]; }
- (void)setURLs:(NSArray *)urls { [self setObjects:urls ?: @[]]; }
- (BOOL)hasURLs { return self.URLs.count > 0; }

- (UIImage *)image { return self.images.firstObject; }
- (void)setImage:(UIImage *)image { self.images = image ? @[image] : nil; }
- (NSArray *)images { return [self valuesForPasteboardType:@"public.image" inItemSet:nil]; }
- (void)setImages:(NSArray *)images { [self setObjects:images ?: @[]]; }
- (BOOL)hasImages { return self.images.count > 0; }

- (UIColor *)color { return self.colors.firstObject; }
- (void)setColor:(UIColor *)color { self.colors = color ? @[color] : nil; }
- (NSArray *)colors { return [self valuesForPasteboardType:@"com.apple.uikit.color" inItemSet:nil]; }
- (void)setColors:(NSArray *)colors { [self setObjects:colors ?: @[]]; }
- (BOOL)hasColors { return self.colors.count > 0; }

// No system detection service is consulted for simulated content.
typedef NSSet<UIPasteboardDetectionPattern> AppsimDetectedPatterns;
typedef NSDictionary<UIPasteboardDetectionPattern, id> AppsimDetectedValues;

- (void)detectPatternsForPatterns:(NSSet *)patterns
                completionHandler:(void (^)(AppsimDetectedPatterns *, NSError *))done {
    done([NSSet set], nil);
}
- (void)detectPatternsForPatterns:(NSSet *)patterns inItemSet:(NSIndexSet *)items
                completionHandler:(void (^)(NSArray<AppsimDetectedPatterns *> *, NSError *))done {
    done(@[], nil);
}
- (void)detectValuesForPatterns:(NSSet *)patterns
              completionHandler:(void (^)(AppsimDetectedValues *, NSError *))done {
    done(@{}, nil);
}
- (void)detectValuesForPatterns:(NSSet *)patterns inItemSet:(NSIndexSet *)items
              completionHandler:(void (^)(NSArray<AppsimDetectedValues *> *, NSError *))done {
    done(@[], nil);
}

@end

static AppsimMemoryBoard *generalBoard;
static NSMutableDictionary<NSString *, AppsimMemoryBoard *> *namedBoards;

static UIPasteboard *getGeneral(id cls, SEL selector) { return generalBoard; }

static UIPasteboard *getNamed(id cls, SEL selector, NSString *name, BOOL create) {
    if ([name isEqual:UIPasteboardNameGeneral]) return generalBoard;
    if (!name.length) return nil;
    @synchronized (namedBoards) {
        if (!namedBoards[name] && create) namedBoards[name] = [AppsimMemoryBoard boardNamed:name];
        return namedBoards[name];
    }
}

static UIPasteboard *getUnique(id cls, SEL selector) {
    return getNamed(cls, selector, NSUUID.UUID.UUIDString, YES);
}

static void removeNamed(id cls, SEL selector, NSString *name) {
    if (!name.length || [name isEqual:UIPasteboardNameGeneral]) return;
    @synchronized (namedBoards) { [namedBoards removeObjectForKey:name]; }
}

UIPasteboard *appsim_local_board(void) {
    if (!generalBoard) return nil;
    // UIKit can wrap the factory during launch. Check the actual object
    // before sending any message that reads or writes pasteboard contents.
    UIPasteboard *candidate = UIPasteboard.generalPasteboard;
    if (object_getClass(candidate) != AppsimMemoryBoard.class) return nil;
    if (candidate == generalBoard) return generalBoard;
    @synchronized (namedBoards) {
        for (AppsimMemoryBoard *board in namedBoards.objectEnumerator)
            if (candidate == board) return board;
    }
    return nil;
}

BOOL appsim_copy_share_items(NSArray<NSDictionary *> *items) {
    UIPasteboard *board = appsim_local_board();
    if (!board || !items.count) return NO;
    board.items = items;
    return YES;
}

// Linked after the platform selector adapters. There is no fallback to a
// shared pasteboard if installation is incomplete or another hook wins.
__attribute__((constructor)) static void installLocalBoard(void) {
    if (!getenv("APPSIM_SOCK")) return;
    @autoreleasepool {
        SEL selectors[] = {@selector(pasteboardWithName:create:), @selector(pasteboardWithUniqueName),
                           @selector(removePasteboardWithName:), @selector(generalPasteboard)};
        IMP replacements[] = {(IMP)getNamed, (IMP)getUnique, (IMP)removeNamed, (IMP)getGeneral};
        Class meta = object_getClass(UIPasteboard.class);
        if (!class_getInstanceMethod(meta, @selector(generalPasteboard))) return;
        namedBoards = [NSMutableDictionary dictionary];
        generalBoard = [AppsimMemoryBoard boardNamed:UIPasteboardNameGeneral];
        for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(SEL); ++i) {
            Method m = class_getInstanceMethod(meta, selectors[i]);
            // Some platforms omit deprecated named-board methods. Only
            // exported entry points need redirection to local storage.
            if (m) class_replaceMethod(meta, selectors[i], replacements[i], method_getTypeEncoding(m));
        }
    }
}

static UIWindowScene *appScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.activationState == UISceneActivationStateForegroundActive) return scene;
        if (!fallback) fallback = scene;
    }
    return fallback;
}

static BOOL declaredScheme(NSString *scheme) {
    if (!scheme.length || [@[@"file", @"http", @"https", @"ftp", @"data", @"javascript",
                             @"mailto", @"tel", @"sms", @"facetime", @"itms-apps", @"app-settings"]
                           containsObject:scheme.lowercaseString]) return NO;
    id groups = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleURLTypes"];
    if (![groups isKindOfClass:NSArray.class]) return NO;
    for (id group in groups) {
        if (![group isKindOfClass:NSDictionary.class]) continue;
        id schemes = group[@"CFBundleURLSchemes"];
        if (![schemes isKindOfClass:NSArray.class]) continue;
        for (id registered in schemes) {
            if ([registered isKindOfClass:NSString.class] &&
                [scheme caseInsensitiveCompare:registered] == NSOrderedSame) return YES;
        }
    }
    return NO;
}

static UIOpenURLContext *contextForURL(NSURL *url) {
    // UIKit has no public constructor for a context. Check the platform
    // representation before delivering anything to the app.
    UIOpenURLContext *context;
    @try {
        id contextObject = [NSClassFromString(@"UIOpenURLContext") new];
        id options = [NSClassFromString(@"UISceneOpenURLOptions") new];
        if (!contextObject || !options) return nil;
        [contextObject setValue:url forKey:@"URL"];
        [contextObject setValue:options forKey:@"options"];
        context = contextObject;
        if (![context.URL isEqual:url] || !context.options) return nil;
    } @catch (NSException *exception) {
        return nil;
    }
    return context;
}

UIOpenURLContext *appsim_open_context(NSString *text) {
    if (!boundedString(text, kLinkLimit) ||
        [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
        return nil;
    NSURL *url = [NSURL URLWithString:text encodingInvalidCharacters:NO];
    if (!url || url.user || url.password || !declaredScheme(url.scheme) ||
        ![url.absoluteString isEqualToString:text]) return nil;
    return contextForURL(url);
}

// Deliver to exactly one delegate. Never dispatch through Launch Services.
static BOOL deliverLink(NSURL *url) {
    UIWindowScene *scene = appScene();
    id<UISceneDelegate> delegate = scene.delegate;
    if ([delegate respondsToSelector:@selector(scene:openURLContexts:)]) {
        UIOpenURLContext *context = contextForURL(url);
        if (!context) return NO;
        [delegate scene:scene openURLContexts:[NSSet setWithObject:context]];
        return YES;
    }
    UIApplication *application = UIApplication.sharedApplication;
    id<UIApplicationDelegate> appDelegate = application.delegate;
    if (![appDelegate respondsToSelector:@selector(application:openURL:options:)]) return NO;
    [appDelegate application:application openURL:url options:@{}];
    return YES;
}

static NSDictionary *permissionReport(NSDictionary *geometry) {
    NSMutableDictionary *states = [appsim_permissions_current() mutableCopy];
    NSString *next = states[@"*"];
    [states removeObjectForKey:@"*"];
    return @{@"geometry":geometry, @"states":states, @"next":next,
             @"locationServicesEnabled":@(appsim_location_services_enabled()),
             @"waiting":appsim_pending_permissions()};
}

static NSDictionary *lookReport(NSDictionary *geometry) {
    NSMutableDictionary *result = [look_info() mutableCopy];
    result[@"geometry"] = geometry;
    // Report the same logical region as the app's UIStatusBarManager.
    result[@"statusBar"] = geometry[@"visual"][@"statusBarHeight"];
    // The last show notification can precede a rotation or dismissal.
    result[@"keyboardFrame"] = NSStringFromCGRect(keyboard_frame());
    UIWindowScene *scene = appScene();
    result[@"idiom"] = @(scene.traitCollection.userInterfaceIdiom);
    // uname() called from the agent observes the host. Use the same profile
    // used by the app-facing device hooks when one is configured.
    const char *profile = getenv("APPSIM_PHONE");
    // Machine identifiers contain a comma. Skip exactly the six geometry
    // fields and keep the entire identifier before the text-size suffix.
    char machine[32];
    if (profile && sscanf(profile, "%*f,%*f,%*f,%*f,%*f,%*f,%31[^/]", machine) == 1)
        result[@"machine"] = @(machine);
    return result;
}

NSDictionary *appsim_simulation(NSDictionary *request, NSDictionary *geometry) {
    NSString *command = request[@"cmd"];
    NSDictionary *invalid = @{@"error": @"invalid_request"};
    NSDictionary *unsupported = @{@"error": @"unsupported"};
    NSString *value = request[@"value"];
    if ([command isEqual:@"look"]) return lookReport(geometry);
    if ([command isEqual:@"permissions"]) return permissionReport(geometry);
    if ([command isEqual:@"clipboard"]) {
        UIPasteboard *board = appsim_local_board();
        if (!board) return unsupported;
        NSString *text = board.string ?: @"";
        if (!boundedString(text, AppsimClipboardLimit)) return @{@"error":@"oversize"};
        return @{@"geometry":geometry, @"text":text};
    }

    if ([command isEqual:@"set_clipboard"]) {
        UIPasteboard *board = appsim_local_board();
        if (!board) return unsupported;
        if (!boundedString(request[@"text"], AppsimClipboardLimit)) return invalid;
        NSString *text = request[@"text"];
        board.string = text.length ? text : nil;
    } else if ([command isEqual:@"display_setting"] || [command isEqual:@"accessibility_setting"]) {
        AppsimPreferenceGroup group = [command isEqual:@"display_setting"]
            ? AppsimDisplaySettings : AppsimAccessibilityStatus;
        NSString *name = request[@"name"];
        if (!boundedString(name, 32) || !boundedString(value, 8) ||
            !appsim_preference_set(group, name, value)) return invalid;
    } else if ([command isEqual:@"appearance"]) {
        if (![@[@"light", @"dark", @"system"] containsObject:value]) return invalid;
        if (look_set(@"appearance", value)) return unsupported;
    } else if ([command isEqual:@"text_size"]) {
        NSArray *sizes = @[@"XS", @"S", @"M", @"L", @"XL", @"XXL", @"XXXL", @"AccessibilityM",
                           @"AccessibilityL", @"AccessibilityXL", @"AccessibilityXXL", @"AccessibilityXXXL"];
        if (![sizes containsObject:value]) return invalid;
        if (!appsim_phone_set_text_size(appScene(), value)) return unsupported;
    } else if ([command isEqual:@"permission"]) {
        NSString *name = request[@"name"];
        if (![name isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class] ||
            !appsim_permission_valid(name, value)) return invalid;
        if (!appsim_answer_permission(name, value)) return @{@"error":@"storage_failed"};
    } else if ([command isEqual:@"location"]) {
        NSArray *fields = @[@"cmd", @"sequence", @"deadline", @"readOnly", @"enabled", @"lat", @"lon"];
        for (NSString *key in request) if (![fields containsObject:key]) return invalid;
        id enabled = request[@"enabled"], lat = request[@"lat"], lon = request[@"lon"];
        if (enabled) {
            if (lat || lon || ![enabled isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)enabled) != CFBooleanGetTypeID()) return invalid;
            if (!appsim_location_enable([enabled boolValue])) return unsupported;
        } else {
            if (![lat isKindOfClass:NSNumber.class] || ![lon isKindOfClass:NSNumber.class]
                || CFGetTypeID((__bridge CFTypeRef)lat) == CFBooleanGetTypeID()
                || CFGetTypeID((__bridge CFTypeRef)lon) == CFBooleanGetTypeID()) return invalid;
            double a = [lat doubleValue], b = [lon doubleValue];
            if (!isfinite(a) || !isfinite(b) || fabs(a) > 90 || fabs(b) > 180) return invalid;
            if (!appsim_location_set(a, b)) return unsupported;
        }
    } else if ([command isEqual:@"open"]) {
        NSString *input = request[@"url"];
        if (!boundedString(input, kLinkLimit) ||
            [input rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
            return invalid;
        NSURL *url = [NSURL URLWithString:input encodingInvalidCharacters:NO];
        if (!url.scheme.length || url.user || url.password) return invalid;
        if (!declaredScheme(url.scheme) || !deliverLink(url)) return unsupported;
    } else {
        return nil;
    }
    return @{@"dispatched":@YES};
}
