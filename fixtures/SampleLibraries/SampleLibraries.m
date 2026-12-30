#import <Contacts/Contacts.h>
#import <EventKit/EventKit.h>
#import <Photos/Photos.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// This fixture must also be inert when installed outside the opted-in engine.
// Verify the active implementations before constructing a store or fetching.
static BOOL simulated(void) {
    Class factories = NSClassFromString(@"AppsimSampleFactories");
    if (!factories) return NO;
    SEL fetch = @selector(fetchAssetsWithMediaType:options:);
    SEL manager = @selector(defaultManager);
    Method allocator = class_getClassMethod(CNContactStore.class, @selector(alloc));
    return allocator &&
        method_getImplementation(allocator) != method_getImplementation(class_getClassMethod(NSObject.class, @selector(alloc))) &&
        method_getImplementation(allocator) == method_getImplementation(class_getClassMethod(EKEventStore.class, @selector(alloc))) &&
        method_getImplementation(class_getClassMethod(PHAsset.class, fetch)) ==
            method_getImplementation(class_getClassMethod(factories, fetch)) &&
        method_getImplementation(class_getClassMethod(PHImageManager.class, manager)) ==
            method_getImplementation(class_getClassMethod(factories, manager));
}

@interface LibraryScreen : UIViewController
@property(strong) CNContactStore *addressBook;
@property(strong) EKEventStore *schedule;
@property(strong) PHAsset *selected;
@property(strong) UILabel *contacts;
@property(strong) UILabel *events;
@property(strong) UILabel *photos;
@property(strong) UILabel *imageStatus;
@property(strong) UIImageView *preview;
@end

@implementation LibraryScreen
- (UILabel *)label:(NSString *)identifier at:(CGFloat)y {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(20, y, 340, 36)];
    label.font = [UIFont systemFontOfSize:16];
    label.accessibilityIdentifier = identifier;
    label.text = @"Waiting";
    [self.view addSubview:label];
    return label;
}
- (void)button:(NSString *)identifier title:(NSString *)title action:(SEL)action at:(CGFloat)y {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = CGRectMake(20, y, 340, 44);
    button.accessibilityIdentifier = identifier;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *title = [self label:@"title" at:78];
    title.font = [UIFont boldSystemFontOfSize:22];
    title.text = @"Samples unavailable";
    if (!simulated()) return;
    self.addressBook = [CNContactStore new];
    self.schedule = [[EKEventStore alloc] init];
    if (![self.addressBook isKindOfClass:NSClassFromString(@"AppsimSampleContactStore")] ||
        ![self.schedule isKindOfClass:NSClassFromString(@"AppsimSampleEventStore")]) return;
    title.text = @"Sample libraries";
    self.contacts = [self label:@"contacts" at:125];
    self.events = [self label:@"calendar" at:163];
    self.photos = [self label:@"photos" at:201];
    self.imageStatus = [self label:@"image" at:239];
    [self button:@"read" title:@"Read libraries" action:@selector(readLibraries) at:287];
    [self button:@"load" title:@"Load last selection" action:@selector(loadSelection) at:333];
    [self button:@"cancel" title:@"Cancel preview" action:@selector(cancelPreview) at:379];
    self.preview = [[UIImageView alloc] initWithFrame:CGRectMake(110, 438, 160, 160)];
    self.preview.contentMode = UIViewContentModeScaleAspectFit;
    [self.view addSubview:self.preview];
}

- (NSString *)readContacts {
    NSArray *keys = @[CNContactIdentifierKey, CNContactGivenNameKey, CNContactFamilyNameKey,
                      CNContactEmailAddressesKey, CNContactPhoneNumbersKey];
    CNContactFetchRequest *request = [[CNContactFetchRequest alloc] initWithKeysToFetch:keys];
    NSMutableArray *names = [NSMutableArray array];
    NSError *error = nil;
    BOOL success = [self.addressBook enumerateContactsWithFetchRequest:request error:&error
        usingBlock:^(CNContact *contact, BOOL *stop) {
            if (contact.identifier.length && contact.phoneNumbers.firstObject.value.stringValue.length &&
                [contact.emailAddresses.firstObject.value hasSuffix:@"@example.test"])
                [names addObject:[NSString stringWithFormat:@"%@ %@", contact.givenName, contact.familyName]];
        }];
    if (!success) return [error.domain isEqual:CNErrorDomain] && error.code == CNErrorCodeAuthorizationDenied
        ? @"Contacts unavailable" : @"Unexpected contact error";
    __block NSUInteger visits = 0;
    [self.addressBook enumerateContactsWithFetchRequest:request error:nil usingBlock:^(CNContact *value, BOOL *stop) {
        ++visits;
        *stop = YES;
    }];
    NSPredicate *query = [CNContact predicateForContactsMatchingName:@"ave"];
    NSArray<CNContact *> *matches = [self.addressBook unifiedContactsMatchingPredicate:query
                                                                          keysToFetch:keys error:&error];
    if (!matches) return [NSString stringWithFormat:@"Contact query error %ld", (long)error.code];
    CNFetchResult<NSEnumerator<CNContact *> *> *result =
        [self.addressBook enumeratorForContactFetchRequest:request error:&error];
    if (visits != 1) return @"Invalid contact stop";
    if (matches.count != 1) return [NSString stringWithFormat:@"Contact matches %lu", (unsigned long)matches.count];
    NSUInteger enumerated = result.value.allObjects.count;
    if (enumerated != names.count)
        return [NSString stringWithFormat:@"Contact enumerator %lu of %lu", (unsigned long)enumerated, (unsigned long)names.count];
    // Contact requests can copy their predicate before a later fetch.
    NSString *identifier = matches.firstObject.identifier;
    request.predicate = [[CNContact predicateForContactsWithIdentifiers:@[identifier]] copy];
    result = [self.addressBook enumeratorForContactFetchRequest:request error:&error];
    NSArray<CNContact *> *byID = result.value.allObjects;
    if (byID.count != 1 || ![byID.firstObject.identifier isEqual:identifier]) return @"Invalid contact identifier";
    return [names componentsJoinedByString:@", "];
}

- (NSString *)readEvents {
    NSDate *start = [NSDate dateWithTimeIntervalSince1970:1800439200];
    NSArray *calendars = [self.schedule calendarsForEntityType:EKEntityTypeEvent];
    NSPredicate *both = [self.schedule predicateForEventsWithStartDate:start
        endDate:[start dateByAddingTimeInterval:2 * 86400] calendars:calendars];
    NSArray<EKEvent *> *events = [self.schedule eventsMatchingPredicate:[both copy]];
    if (!calendars.count && !events.count) return @"No events";
    NSPredicate *gap = [self.schedule predicateForEventsWithStartDate:[start dateByAddingTimeInterval:3600]
        endDate:[start dateByAddingTimeInterval:28 * 3600] calendars:nil];
    NSPredicate *inside = [self.schedule predicateForEventsWithStartDate:[start dateByAddingTimeInterval:30]
        endDate:[start dateByAddingTimeInterval:60] calendars:nil];
    NSArray<EKEvent *> *overlap = [self.schedule eventsMatchingPredicate:inside];
    if ([self.schedule eventsMatchingPredicate:gap].count || overlap.count != 1 ||
        ![overlap.firstObject.eventIdentifier isEqual:events.firstObject.eventIdentifier] ||
        ![events.firstObject.calendar.calendarIdentifier isEqual:[calendars.firstObject calendarIdentifier]] ||
        [events.firstObject.endDate timeIntervalSinceDate:events.firstObject.startDate] != 3600)
        return @"Invalid event range";
    return [[events valueForKey:@"title"] componentsJoinedByString:@", "];
}

- (void)readLibraries {
    self.contacts.text = [self readContacts];
    self.events.text = [self readEvents];
    PHFetchResult<PHAsset *> *pictures = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:nil];
    NSMutableArray *sizes = [NSMutableArray array];
    for (PHAsset *item in pictures) {
        [sizes addObject:[NSString stringWithFormat:@"%lux%lu", (unsigned long)item.pixelWidth,
                          (unsigned long)item.pixelHeight]];
    }
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit = 1;
    PHFetchResult<PHAsset *> *newest = [PHAsset fetchAssetsWithOptions:options];
    if ([PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:nil].count ||
        newest.count != MIN(1, pictures.count) ||
        (pictures.count && ![pictures.lastObject.localIdentifier isEqual:newest.firstObject.localIdentifier])) {
        self.photos.text = @"Invalid photo filter";
        return;
    }
    self.photos.text = pictures.count ? [sizes componentsJoinedByString:@", "] : @"No pictures";
    if (pictures.count) {
        self.selected = pictures[pictures.count - 1];
        PHImageRequestOptions *full = [PHImageRequestOptions new];
        full.synchronous = YES;
        __block BOOL decoded = NO;
        [PHImageManager.defaultManager requestImageDataAndOrientationForAsset:self.selected options:full
            resultHandler:^(NSData *data, NSString *type, CGImagePropertyOrientation orientation, NSDictionary *info) {
                UIImage *source = data ? [UIImage imageWithData:data] : nil;
                decoded = [type isEqual:@"public.png"] && orientation == kCGImagePropertyOrientationUp &&
                    source.CGImage && CGImageGetWidth(source.CGImage) == self.selected.pixelWidth &&
                    CGImageGetHeight(source.CGImage) == self.selected.pixelHeight;
            }];
        if (!decoded) {
            self.imageStatus.text = @"Invalid photo bytes";
            return;
        }
    }
    self.preview.image = nil;
    self.imageStatus.text = @"No selection";
    if (pictures.count) [self requestPreview:NO synchronous:YES];
}

- (void)requestPreview:(BOOL)cancel synchronous:(BOOL)synchronous {
    if (!self.selected) return;
    self.preview.image = nil;
    self.imageStatus.text = @"Loading";
    PHImageRequestOptions *options = [PHImageRequestOptions new];
    options.synchronous = synchronous;
    PHImageManager *manager = PHImageManager.defaultManager;
    PHImageRequestID request = [manager requestImageForAsset:self.selected targetSize:CGSizeMake(160, 160)
        contentMode:PHImageContentModeAspectFit options:options resultHandler:^(UIImage *image, NSDictionary *info) {
            self.preview.image = image;
            if (image.CGImage) {
                self.imageStatus.text = [NSString stringWithFormat:@"Preview %zux%zu",
                    CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)];
            } else if ([info[PHImageCancelledKey] boolValue]) self.imageStatus.text = @"Cancelled";
            else if ([info[PHImageErrorKey] code] == PHPhotosErrorAccessUserDenied) self.imageStatus.text = @"Denied";
            else self.imageStatus.text = @"Unexpected image error";
        }];
    if (cancel) [manager cancelImageRequest:request];
}
- (void)loadSelection { [self requestPreview:NO synchronous:NO]; }
- (void)cancelPreview { [self requestPreview:YES synchronous:NO]; }
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [LibraryScreen new];
    [self.window makeKeyAndVisible];
}
@end
@interface SampleApp : UIResponder <UIApplicationDelegate>
@end
@implementation SampleApp
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(SampleApp.class)); }
}
