#import "sample_libraries.h"
#import "permission_store.h"
#import <Contacts/Contacts.h>
#import <EventKit/EventKit.h>
#import <Photos/Photos.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <math.h>

// The same immutable grant snapshot drives both status and reads. Limited
// calendar authorization is write-only. An add-only photo grant cannot read.
static NSUInteger visible(NSDictionary *grants, NSString *service) {
    NSString *value = grants[service];
    if ([value isEqual:@"granted"]) return 2;
    if ([value isEqual:@"limited"] && ![service isEqual:@"calendar"]) return 1;
    return 0;
}

static BOOL installed;

NSDictionary *appsim_sample_libraries_command(NSDictionary *request) {
    if (![request[@"cmd"] isEqual:@"sample_libraries"]) return nil;
    if (!installed) return @{@"error": @"unsupported"};
    NSDictionary *grants = appsim_permissions_current();
    return @{@"contacts": @(visible(grants, @"contacts")),
             @"calendar": @(visible(grants, @"calendar")),
             @"photos": @(visible(grants, @"photos"))};
}

static BOOL fail(NSError **error, NSErrorDomain domain, NSInteger code) {
    if (error) *error = [NSError errorWithDomain:domain code:code userInfo:nil];
    return NO;
}

// MARK: - Contacts

// Detached value objects support normal contact formatting. Never retain a
// mutable contact across queries or pass it to a framework store.
@interface AppsimSampleContact : CNMutableContact
@property(copy) NSString *sampleID;
@end

@implementation AppsimSampleContact
- (NSString *)identifier { return self.sampleID ?: super.identifier; }
@end

@interface AppsimSampleContactResult : CNFetchResult
@property(strong) NSEnumerator<CNContact *> *entries;
@end
@implementation AppsimSampleContactResult
- (id)value { return self.entries; }
- (NSData *)currentHistoryToken { return [NSData data]; }
@end

static CNContact *contactAt(NSUInteger index) {
    AppsimSampleContact *contact = [AppsimSampleContact new];
    contact.sampleID = index ? @"sample-contact-2" : @"sample-contact-1";
    contact.givenName = index ? @"Robin" : @"Avery";
    contact.familyName = index ? @"Vale" : @"Stone";
    NSString *email = index ? @"robin@example.test" : @"avery@example.test";
    NSString *number = index ? @"+12025550132" : @"+12025550131";
    contact.emailAddresses = @[[CNLabeledValue labeledValueWithLabel:CNLabelHome value:email]];
    contact.phoneNumbers = @[[CNLabeledValue labeledValueWithLabel:CNLabelPhoneNumberMobile
                                                    value:[CNPhoneNumber phoneNumberWithStringValue:number]]];
    return contact;
}

// CNContactFetchRequest copies its predicate. Attaching a marker to a
// Foundation block predicate loses it on copy. Keep both the service and
// the test on an immutable predicate that survives a request copy.
@interface AppsimSamplePredicate : NSPredicate
@property(copy) BOOL (^test)(id);
@property Class recordClass;
@end
@implementation AppsimSamplePredicate
- (id)copyWithZone:(NSZone *)zone { return self; }
- (NSPredicate *)predicateWithSubstitutionVariables:(NSDictionary *)variables { return self; }
- (BOOL)evaluateWithObject:(id)object {
    return [object isKindOfClass:self.recordClass] && self.test(object);
}
- (BOOL)evaluateWithObject:(id)object substitutionVariables:(NSDictionary *)variables {
    return [self evaluateWithObject:object];
}
@end

static BOOL samplePredicateFor(NSPredicate *predicate, Class recordClass) {
    return [predicate isKindOfClass:AppsimSamplePredicate.class] &&
        ((AppsimSamplePredicate *)predicate).recordClass == recordClass;
}

static NSPredicate *contactPredicate(BOOL (^test)(CNContact *)) {
    AppsimSamplePredicate *predicate = class_createInstance(AppsimSamplePredicate.class, 0);
    predicate.recordClass = CNContact.class;
    predicate.test = ^BOOL(id contact) { return test(contact); };
    return predicate;
}

@interface AppsimSampleContactStore : CNContactStore
@end

@implementation AppsimSampleContactStore
- (BOOL)enumerateContactsWithFetchRequest:(CNContactFetchRequest *)request
                                   error:(NSError **)error
                              usingBlock:(void (NS_NOESCAPE ^)(CNContact *, BOOL *))visitor {
    NSUInteger count = visible(appsim_permissions_current(), @"contacts");
    if (!count) return fail(error, CNErrorDomain, CNErrorCodeAuthorizationDenied);
    NSPredicate *predicate = request.predicate;
    if (predicate && !samplePredicateFor(predicate, CNContact.class))
        return fail(error, CNErrorDomain, CNErrorCodePredicateInvalid);
    BOOL stop = NO;
    for (NSUInteger i = 0; i < count && !stop; ++i) {
        if (i >= visible(appsim_permissions_current(), @"contacts")) break;
        CNContact *contact = contactAt(i);
        if (!predicate || [predicate evaluateWithObject:contact]) visitor(contact, &stop);
    }
    return YES;
}

- (NSArray<CNContact *> *)unifiedContactsMatchingPredicate:(NSPredicate *)predicate
                                              keysToFetch:(NSArray *)keys error:(NSError **)error {
    CNContactFetchRequest *request = [[CNContactFetchRequest alloc] initWithKeysToFetch:keys];
    request.predicate = predicate;
    NSMutableArray *result = [NSMutableArray array];
    BOOL ok = [self enumerateContactsWithFetchRequest:request error:error usingBlock:^(CNContact *entry, BOOL *stop) {
        [result addObject:entry];
    }];
    return ok ? [result copy] : nil;
}

- (CNFetchResult *)enumeratorForContactFetchRequest:(CNContactFetchRequest *)request error:(NSError **)error {
    NSArray *matches = [self unifiedContactsMatchingPredicate:request.predicate
                                                 keysToFetch:request.keysToFetch error:error];
    if (!matches) return nil;
    AppsimSampleContactResult *result = class_createInstance(AppsimSampleContactResult.class, 0);
    result.entries = matches.objectEnumerator;
    return result;
}

- (CNContact *)unifiedContactWithIdentifier:(NSString *)identifier
                               keysToFetch:(NSArray *)keys error:(NSError **)error {
    NSUInteger count = visible(appsim_permissions_current(), @"contacts");
    for (NSUInteger i = 0; i < count; ++i) {
        CNContact *contact = contactAt(i);
        if ([identifier isEqual:contact.identifier]) return contact;
    }
    fail(error, CNErrorDomain, count ? CNErrorCodeRecordDoesNotExist : CNErrorCodeAuthorizationDenied);
    return nil;
}
- (BOOL)executeSaveRequest:(CNSaveRequest *)request error:(NSError **)error {
    return fail(error, CNErrorDomain, CNErrorCodeRecordNotWritable);
}
- (NSArray *)groupsMatchingPredicate:(NSPredicate *)predicate error:(NSError **)error { return @[]; }
- (NSArray *)containersMatchingPredicate:(NSPredicate *)predicate error:(NSError **)error { return @[]; }
- (NSString *)defaultContainerIdentifier { return nil; }
- (NSData *)currentHistoryToken { return nil; }
- (CNFetchResult *)enumeratorForChangeHistoryFetchRequest:(CNChangeHistoryFetchRequest *)request
                                                   error:(NSError **)error {
    fail(error, CNErrorDomain, CNErrorCodeFeatureNotAvailable);
    return nil;
}
@end

// MARK: - EventKit

// Both events are fixed in UTC so a test can freeze the instance clock or
// query a known range without depending on the host's locale or clock.
static NSDate *sampleDate(NSUInteger index) {
    // 2027-01-20 10:00 and 2027-01-21 14:00 UTC.
    return [NSDate dateWithTimeIntervalSince1970:1800439200 + (index ? 28 * 3600 : 0)];
}

@interface AppsimSampleCalendar : EKCalendar
@end
@implementation AppsimSampleCalendar
- (NSString *)calendarIdentifier { return @"sample-calendar"; }
- (NSString *)title { return @"Sample calendar"; }
- (EKSource *)source { return nil; }
- (EKCalendarType)type { return EKCalendarTypeLocal; }
- (BOOL)allowsContentModifications { return NO; }
- (BOOL)isImmutable { return YES; }
- (BOOL)isSubscribed { return NO; }
- (EKEntityMask)allowedEntityTypes { return EKEntityMaskEvent; }
- (CGColorRef)CGColor { return UIColor.systemTealColor.CGColor; }
@end

@interface AppsimSampleEvent : EKEvent
@property NSUInteger sampleIndex;
@property(strong) EKCalendar *sampleCalendar;
@end
@implementation AppsimSampleEvent
- (NSString *)eventIdentifier { return self.sampleIndex ? @"sample-event-2" : @"sample-event-1"; }
- (NSString *)calendarItemIdentifier { return self.eventIdentifier; }
- (NSString *)calendarItemExternalIdentifier { return self.eventIdentifier; }
- (NSString *)title { return self.sampleIndex ? @"Sketch workshop" : @"Garden walk"; }
- (NSDate *)startDate { return sampleDate(self.sampleIndex); }
- (NSDate *)endDate { return [self.startDate dateByAddingTimeInterval:3600]; }
- (NSTimeZone *)timeZone { return [NSTimeZone timeZoneForSecondsFromGMT:0]; }
- (EKCalendar *)calendar { return self.sampleCalendar; }
- (BOOL)isAllDay { return NO; }
- (NSString *)location { return self.sampleIndex ? @"Studio" : @"Park"; }
- (NSString *)notes { return nil; }
- (NSURL *)URL { return nil; }
- (NSArray *)attendees { return nil; }
- (NSArray *)alarms { return nil; }
- (NSArray *)recurrenceRules { return nil; }
- (EKEventStatus)status { return EKEventStatusConfirmed; }
- (EKEventAvailability)availability { return EKEventAvailabilityBusy; }
- (NSComparisonResult)compareStartDateWithEvent:(EKEvent *)other {
    return [self.startDate compare:other.startDate];
}
@end

static BOOL calendarWriteError(NSError **error) {
    return fail(error, EKErrorDomain, EKErrorCalendarReadOnly);
}

@interface AppsimSampleEventStore : EKEventStore
@end
@implementation AppsimSampleEventStore
- (instancetype)initWithSources:(NSArray *)sources { return self; }
- (instancetype)initWithAccessToEntityTypes:(EKEntityMask)entityTypes { return self; }
- (NSString *)eventStoreIdentifier { return @"sample-event-store"; }
- (NSArray *)sources { return @[]; }
- (NSArray *)delegateSources { return @[]; }
- (EKSource *)sourceWithIdentifier:(NSString *)identifier { return nil; }
- (EKCalendar *)defaultCalendarForNewEvents { return nil; }
- (EKCalendar *)defaultCalendarForNewReminders { return nil; }
- (NSArray *)calendars { return [self calendarsForEntityType:EKEntityTypeEvent]; }
- (NSArray *)calendarsForEntityType:(EKEntityType)type {
    if (type != EKEntityTypeEvent || !visible(appsim_permissions_current(), @"calendar")) return @[];
    return @[class_createInstance(AppsimSampleCalendar.class, 0)];
}
- (EKCalendar *)calendarWithIdentifier:(NSString *)identifier {
    EKCalendar *calendar = [self calendarsForEntityType:EKEntityTypeEvent].firstObject;
    return [identifier isEqual:calendar.calendarIdentifier] ? calendar : nil;
}
- (NSPredicate *)predicateForEventsWithStartDate:(NSDate *)start endDate:(NSDate *)end
                                     calendars:(NSArray<EKCalendar *> *)calendars {
    BOOL included = !calendars;
    for (EKCalendar *calendar in calendars) {
        if ([calendar isKindOfClass:AppsimSampleCalendar.class]) included = YES;
    }
    AppsimSamplePredicate *predicate = class_createInstance(AppsimSamplePredicate.class, 0);
    predicate.recordClass = EKEvent.class;
    predicate.test = ^BOOL(id object) {
        EKEvent *event = object;
        return included && start && end && [start compare:end] == NSOrderedAscending &&
            [event.startDate compare:end] == NSOrderedAscending &&
            [event.endDate compare:start] == NSOrderedDescending;
    };
    return predicate;
}
- (void)enumerateEventsMatchingPredicate:(NSPredicate *)predicate usingBlock:(EKEventSearchCallback)visitor {
    if (!samplePredicateFor(predicate, EKEvent.class)) return;
    EKCalendar *calendar = [self calendarsForEntityType:EKEntityTypeEvent].firstObject;
    if (!calendar) return;
    BOOL stop = NO;
    for (NSUInteger i = 0; i < 2 && !stop; ++i) {
        if (!visible(appsim_permissions_current(), @"calendar")) break;
        AppsimSampleEvent *event = class_createInstance(AppsimSampleEvent.class, 0);
        event.sampleIndex = i;
        event.sampleCalendar = calendar;
        if ([predicate evaluateWithObject:event]) visitor(event, &stop);
    }
}
- (NSArray *)eventsMatchingPredicate:(NSPredicate *)predicate {
    NSMutableArray *events = [NSMutableArray array];
    [self enumerateEventsMatchingPredicate:predicate usingBlock:^(EKEvent *event, BOOL *stop) {
        [events addObject:event];
    }];
    return [events copy];
}
- (EKEvent *)eventWithIdentifier:(NSString *)identifier {
    NSPredicate *all = [self predicateForEventsWithStartDate:NSDate.distantPast
                                                    endDate:NSDate.distantFuture calendars:nil];
    for (EKEvent *event in [self eventsMatchingPredicate:all]) {
        if ([identifier isEqual:event.eventIdentifier]) return event;
    }
    return nil;
}
- (EKCalendarItem *)calendarItemWithIdentifier:(NSString *)identifier {
    return [self eventWithIdentifier:identifier];
}
- (NSArray *)calendarItemsWithExternalIdentifier:(NSString *)identifier {
    EKEvent *event = [self eventWithIdentifier:identifier];
    return event ? @[event] : @[];
}
- (BOOL)saveEvent:(EKEvent *)event span:(EKSpan)span error:(NSError **)error {
    return calendarWriteError(error);
}
- (BOOL)saveEvent:(EKEvent *)event span:(EKSpan)span commit:(BOOL)commit error:(NSError **)error {
    return calendarWriteError(error);
}
- (BOOL)removeEvent:(EKEvent *)event span:(EKSpan)span error:(NSError **)error {
    return calendarWriteError(error);
}
- (BOOL)removeEvent:(EKEvent *)event span:(EKSpan)span commit:(BOOL)commit error:(NSError **)error {
    return calendarWriteError(error);
}
- (BOOL)saveCalendar:(EKCalendar *)calendar commit:(BOOL)commit error:(NSError **)error {
    return calendarWriteError(error);
}
- (BOOL)removeCalendar:(EKCalendar *)calendar commit:(BOOL)commit error:(NSError **)error {
    return calendarWriteError(error);
}
- (BOOL)saveReminder:(EKReminder *)reminder commit:(BOOL)commit error:(NSError **)error {
    return calendarWriteError(error);
}
- (BOOL)removeReminder:(EKReminder *)reminder commit:(BOOL)commit error:(NSError **)error {
    return calendarWriteError(error);
}
// A reminders query in an app that uses both EventKit services must never
// fall through to an uninitialized framework store.
- (id)fetchRemindersMatchingPredicate:(NSPredicate *)predicate completion:(void (^)(NSArray<EKReminder *> *))reply {
    dispatch_async(dispatch_get_main_queue(), ^{ reply(@[]); });
    return [NSObject new];
}
- (void)cancelFetchRequest:(id)identifier {}
- (NSPredicate *)predicateForRemindersInCalendars:(NSArray *)calendars {
    return [NSPredicate predicateWithValue:NO];
}
- (NSPredicate *)predicateForIncompleteRemindersWithDueDateStarting:(NSDate *)from
                                                             ending:(NSDate *)to calendars:(NSArray *)calendars {
    return [NSPredicate predicateWithValue:NO];
}
- (NSPredicate *)predicateForCompletedRemindersWithCompletionDateStarting:(NSDate *)from
                                                                   ending:(NSDate *)to calendars:(NSArray *)calendars {
    return [NSPredicate predicateWithValue:NO];
}
- (BOOL)commit:(NSError **)error { return calendarWriteError(error); }
- (void)reset {}
- (void)refreshSourcesIfNecessary {}
@end

// MARK: - Photos

@interface AppsimSampleAsset : PHAsset
@property NSUInteger sampleIndex;
@end
@implementation AppsimSampleAsset
- (NSString *)localIdentifier { return self.sampleIndex ? @"sample-photo-2" : @"sample-photo-1"; }
- (NSUInteger)pixelWidth { return self.sampleIndex ? 240 : 320; }
- (NSUInteger)pixelHeight { return self.sampleIndex ? 320 : 240; }
- (PHAssetMediaType)mediaType { return PHAssetMediaTypeImage; }
- (PHAssetMediaSubtype)mediaSubtypes { return PHAssetMediaSubtypeNone; }
- (PHAssetSourceType)sourceType { return PHAssetSourceTypeUserLibrary; }
- (NSDate *)creationDate { return sampleDate(self.sampleIndex); }
- (NSDate *)modificationDate { return self.creationDate; }
- (NSDate *)addedDate { return self.creationDate; }
- (NSTimeInterval)duration { return 0; }
- (BOOL)isHidden { return NO; }
- (BOOL)isFavorite { return self.sampleIndex == 0; }
- (BOOL)representsBurst { return NO; }
- (BOOL)canPerformEditOperation:(PHAssetEditOperation)operation { return NO; }
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

// A fetch result is a snapshot. New fetches and image requests independently
// recheck current authorization, including a switch from full to limited.
@interface AppsimSampleResult : PHFetchResult
@property(copy) NSArray<PHAsset *> *items;
@end
@implementation AppsimSampleResult
- (NSUInteger)count { return self.items.count; }
- (id)firstObject { return self.items.firstObject; }
- (id)lastObject { return self.items.lastObject; }
- (id)objectAtIndex:(NSUInteger)index { return self.items[index]; }
- (id)objectAtIndexedSubscript:(NSUInteger)index { return self.items[index]; }
- (NSArray *)objectsAtIndexes:(NSIndexSet *)indexes { return [self.items objectsAtIndexes:indexes]; }
- (BOOL)containsObject:(id)object { return [self.items containsObject:object]; }
- (NSUInteger)indexOfObject:(id)object { return [self.items indexOfObject:object]; }
- (NSUInteger)indexOfObject:(id)object inRange:(NSRange)range {
    return [self.items indexOfObject:object inRange:range];
}
- (NSUInteger)countOfAssetsWithMediaType:(PHAssetMediaType)type {
    return type == PHAssetMediaTypeImage ? self.count : 0;
}
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                 objects:(id __unsafe_unretained [])objects count:(NSUInteger)length {
    return [self.items countByEnumeratingWithState:state objects:objects count:length];
}
- (void)enumerateObjectsUsingBlock:(void (^)(id, NSUInteger, BOOL *))block {
    [self.items enumerateObjectsUsingBlock:block];
}
- (void)enumerateObjectsWithOptions:(NSEnumerationOptions)options usingBlock:(void (^)(id, NSUInteger, BOOL *))block {
    [self.items enumerateObjectsWithOptions:options usingBlock:block];
}
- (void)enumerateObjectsAtIndexes:(NSIndexSet *)indexes options:(NSEnumerationOptions)options
                      usingBlock:(void (^)(id, NSUInteger, BOOL *))block {
    [self.items enumerateObjectsAtIndexes:indexes options:options usingBlock:block];
}
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

static PHFetchResult *assets(BOOL images, NSArray *identifiers, PHFetchOptions *options) {
    AppsimSampleResult *result = class_createInstance(AppsimSampleResult.class, 0);
    NSMutableArray *items = [NSMutableArray array];
    NSUInteger count = images ? visible(appsim_permissions_current(), @"photos") : 0;
    if (options.includeAssetSourceTypes && !(options.includeAssetSourceTypes & PHAssetSourceTypeUserLibrary))
        count = 0;
    for (NSUInteger i = 0; i < count; ++i) {
        AppsimSampleAsset *item = class_createInstance(AppsimSampleAsset.class, 0);
        item.sampleIndex = i;
        if (identifiers && ![identifiers containsObject:item.localIdentifier]) continue;
        if (options.predicate && ![options.predicate evaluateWithObject:item]) continue;
        [items addObject:item];
    }
    if (options.sortDescriptors.count) [items sortUsingDescriptors:options.sortDescriptors];
    NSUInteger limit = options.fetchLimit;
    result.items = limit && limit < items.count ? [items subarrayWithRange:NSMakeRange(0, limit)] : items;
    return result;
}

static BOOL canReadImage(PHAsset *asset) {
    return [asset isKindOfClass:AppsimSampleAsset.class] &&
        ((AppsimSampleAsset *)asset).sampleIndex < visible(appsim_permissions_current(), @"photos");
}

// Draw in source coordinates. Neither very large targets nor non-finite
// dimensions can cause an unbounded bitmap allocation.
static UIImage *drawPhoto(AppsimSampleAsset *asset, CGSize target, PHImageContentMode mode) {
    CGFloat w = asset.pixelWidth, h = asset.pixelHeight;
    if (CGSizeEqualToSize(target, PHImageManagerMaximumSize)) target = CGSizeMake(w, h);
    if (!isfinite(target.width) || !isfinite(target.height) || target.width < 1 || target.height < 1)
        return nil;
    BOOL fill = mode == PHImageContentModeAspectFill;
    CGFloat x = target.width / w, y = target.height / h;
    CGFloat scale = MIN(1.0, fill ? MAX(x, y) : MIN(x, y));
    CGSize size = CGSizeMake(MAX(1, round(MIN(w * scale, target.width))),
                             MAX(1, round(MIN(h * scale, target.height))));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef ctx = context.CGContext;
        BOOL dusk = asset.sampleIndex != 0;
        CGContextSetRGBFillColor(ctx, dusk ? 0.29 : 0.49, dusk ? 0.25 : 0.79, dusk ? 0.55 : 0.93, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, size.width, size.height));
        CGContextTranslateCTM(ctx, (size.width - w * scale) / 2, (size.height - h * scale) / 2);
        CGContextScaleCTM(ctx, scale, scale);
        CGContextSetRGBFillColor(ctx, 1, 0.83, 0.42, 1);
        CGContextFillEllipseInRect(ctx, CGRectMake(w * (dusk ? 0.19 : 0.59), h * 0.2, 52, 52));
        CGContextSetRGBFillColor(ctx, 0.13, 0.48, 0.5, 1);
        CGContextFillEllipseInRect(ctx, CGRectMake(-w * 0.4, h * 0.53, w * 1.4, h));
        CGContextSetRGBFillColor(ctx, 0.08, 0.25, 0.33, 1);
        CGContextFillEllipseInRect(ctx, CGRectMake(w * 0.15, h * 0.64, w * 1.4, h));
    }];
}

static NSError *photoError(PHPhotosError code) {
    return [NSError errorWithDomain:PHPhotosErrorDomain code:code userInfo:nil];
}

@interface AppsimSampleImageManager : PHCachingImageManager
@property(strong) NSMutableSet<NSNumber *> *pending;
@property PHImageRequestID nextID;
@end
@implementation AppsimSampleImageManager
- (PHImageRequestID)requestImageForAsset:(PHAsset *)asset targetSize:(CGSize)target
                             contentMode:(PHImageContentMode)mode options:(PHImageRequestOptions *)options
                           resultHandler:(void (^)(UIImage *, NSDictionary *))reply {
    PHImageRequestID requestID;
    @synchronized (self) {
        if (!self.pending) self.pending = [NSMutableSet set];
        do {
            requestID = self.nextID == INT32_MAX ? 1 : self.nextID + 1;
            self.nextID = requestID;
        } while ([self.pending containsObject:@(requestID)]);
        [self.pending addObject:@(requestID)];
    }
    BOOL allowed = canReadImage(asset);
    dispatch_block_t deliver = ^{
        UIImage *image = allowed && canReadImage(asset) ? drawPhoto((id)asset, target, mode) : nil;
        BOOL cancelled;
        @synchronized (self) {
            cancelled = ![self.pending containsObject:@(requestID)];
            [self.pending removeObject:@(requestID)];
        }
        NSMutableDictionary *info = [@{PHImageResultRequestIDKey:@(requestID),
                                        PHImageResultIsInCloudKey:@NO,
                                        PHImageResultIsDegradedKey:@NO} mutableCopy];
        if (cancelled) info[PHImageCancelledKey] = @YES;
        else if (!allowed || !canReadImage(asset)) info[PHImageErrorKey] = photoError(PHPhotosErrorAccessUserDenied);
        else if (!image) info[PHImageErrorKey] = photoError(PHPhotosErrorInvalidResource);
        reply(cancelled || info[PHImageErrorKey] ? nil : image, info);
    };
    if (options.synchronous) deliver();
    else dispatch_async(dispatch_get_main_queue(), deliver);
    return requestID;
}
- (void)cancelImageRequest:(PHImageRequestID)requestID {
    @synchronized (self) { [self.pending removeObject:@(requestID)]; }
}
- (PHImageRequestID)requestImageDataAndOrientationForAsset:(PHAsset *)asset options:(PHImageRequestOptions *)options
      resultHandler:(void (^)(NSData *, NSString *, CGImagePropertyOrientation, NSDictionary *))reply {
    return [self requestImageForAsset:asset targetSize:PHImageManagerMaximumSize
                          contentMode:PHImageContentModeAspectFit options:options
                        resultHandler:^(UIImage *image, NSDictionary *info) {
        reply(image ? UIImagePNGRepresentation(image) : nil, image ? @"public.png" : nil,
              kCGImagePropertyOrientationUp, info);
    }];
}
- (PHImageRequestID)requestImageDataForAsset:(PHAsset *)asset options:(PHImageRequestOptions *)options
      resultHandler:(void (^)(NSData *, NSString *, UIImageOrientation, NSDictionary *))reply {
    return [self requestImageDataAndOrientationForAsset:asset options:options
        resultHandler:^(NSData *data, NSString *type, CGImagePropertyOrientation orientation, NSDictionary *info) {
            reply(data, type, UIImageOrientationUp, info);
        }];
}
- (void)startCachingImagesForAssets:(NSArray *)assets targetSize:(CGSize)target
                        contentMode:(PHImageContentMode)mode options:(PHImageRequestOptions *)options {}
- (void)stopCachingImagesForAssets:(NSArray *)assets targetSize:(CGSize)target
                       contentMode:(PHImageContentMode)mode options:(PHImageRequestOptions *)options {}
- (void)stopCachingImagesForAllAssets {}
@end

// A fixed library has a single revision and never supplies a change history.
@interface AppsimSampleChangeToken : PHPersistentChangeToken
@end
@implementation AppsimSampleChangeToken
- (id)copyWithZone:(NSZone *)zone { return self; }
- (void)encodeWithCoder:(NSCoder *)coder {}
- (instancetype)initWithCoder:(NSCoder *)coder { return self; }
@end

@interface AppsimSamplePhotoLibrary : PHPhotoLibrary
@end
@implementation AppsimSamplePhotoLibrary
- (NSError *)unavailabilityReason { return nil; }
- (void)registerAvailabilityObserver:(id<PHPhotoLibraryAvailabilityObserver>)observer {}
- (void)unregisterAvailabilityObserver:(id<PHPhotoLibraryAvailabilityObserver>)observer {}
- (void)registerChangeObserver:(id<PHPhotoLibraryChangeObserver>)observer {}
- (void)unregisterChangeObserver:(id<PHPhotoLibraryChangeObserver>)observer {}
- (PHPersistentChangeToken *)currentChangeToken {
    static PHPersistentChangeToken *token;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ token = class_createInstance(AppsimSampleChangeToken.class, 0); });
    return token;
}
- (PHPersistentChangeFetchResult *)fetchPersistentChangesSinceToken:(PHPersistentChangeToken *)token
                                                             error:(NSError **)error {
    fail(error, PHPhotosErrorDomain, PHPhotosErrorChangeNotSupported);
    return nil;
}
- (void)performChanges:(dispatch_block_t)changeBlock completionHandler:(void (^)(BOOL, NSError *))reply {
    if (reply) dispatch_async(dispatch_get_main_queue(), ^{ reply(NO, photoError(PHPhotosErrorChangeNotSupported)); });
}
- (BOOL)performChangesAndWait:(dispatch_block_t)changeBlock error:(NSError **)error {
    return fail(error, PHPhotosErrorDomain, PHPhotosErrorChangeNotSupported);
}
@end

// MARK: - Typed factories

@interface AppsimSampleFactories : NSObject
@end
@implementation AppsimSampleFactories
+ (NSPredicate *)predicateForContactsWithIdentifiers:(NSArray *)identifiers {
    NSArray *requested = [identifiers copy];
    return contactPredicate(^BOOL(CNContact *contact) {
        return [requested containsObject:contact.identifier];
    });
}
+ (NSPredicate *)predicateForContactsMatchingName:(NSString *)name {
    NSString *query = [name copy];
    return contactPredicate(^BOOL(CNContact *contact) {
        NSString *full = [NSString stringWithFormat:@"%@ %@", contact.givenName, contact.familyName];
        return query.length && [full rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound;
    });
}
+ (PHImageManager *)defaultManager {
    static AppsimSampleImageManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = class_createInstance(AppsimSampleImageManager.class, 0); });
    return manager;
}
+ (PHPhotoLibrary *)sharedPhotoLibrary {
    static AppsimSamplePhotoLibrary *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ library = class_createInstance(AppsimSamplePhotoLibrary.class, 0); });
    return library;
}
+ (PHFetchResult *)fetchAssetsWithOptions:(PHFetchOptions *)options {
    return assets(YES, nil, options);
}
+ (PHFetchResult *)fetchAssetsWithMediaType:(PHAssetMediaType)type options:(PHFetchOptions *)options {
    return assets(type == PHAssetMediaTypeImage, nil, options);
}
+ (PHFetchResult *)fetchAssetsWithLocalIdentifiers:(NSArray *)identifiers options:(PHFetchOptions *)options {
    return assets(YES, identifiers ?: @[], options);
}
+ (PHFetchResult *)fetchAssetsInAssetCollection:(PHAssetCollection *)collection options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchKeyAssetsInAssetCollection:(PHAssetCollection *)collection options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchAssetsWithBurstIdentifier:(NSString *)identifier options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchAssetCollectionsWithType:(PHAssetCollectionType)type
                                        subtype:(PHAssetCollectionSubtype)subtype options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchAssetCollectionsWithLocalIdentifiers:(NSArray *)ids options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchAssetCollectionsContainingAsset:(PHAsset *)asset
                                              withType:(PHAssetCollectionType)type options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchCollectionsInCollectionList:(PHCollectionList *)list options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchTopLevelUserCollectionsWithOptions:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchCollectionListsWithType:(PHCollectionListType)type
                                       subtype:(PHCollectionListSubtype)subtype options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchCollectionListsWithLocalIdentifiers:(NSArray *)ids options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (PHFetchResult *)fetchCollectionListsContainingCollection:(PHCollection *)collection options:(PHFetchOptions *)options {
    return assets(NO, nil, nil);
}
+ (NSArray *)assetResourcesForAsset:(PHAsset *)asset { return @[]; }
@end

// Preserve the actual framework hierarchy for typed Swift collections. No
// store, result, manager or asset initializes a platform database or session.
// Authorization selectors remain inherited from the permission adapters.
static char concreteKey;

static id sampleAllocWithZone(Class receiver, SEL command, NSZone *zone) NS_RETURNS_RETAINED {
    Class concrete = objc_getAssociatedObject(receiver, &concreteKey) ?: receiver;
    return class_createInstance(concrete, 0);
}
static id sampleAlloc(Class receiver, SEL command) NS_RETURNS_RETAINED {
    return sampleAllocWithZone(receiver, command, NULL);
}
static id sampleNew(Class receiver, SEL command) NS_RETURNS_RETAINED {
    return [sampleAlloc(receiver, command) init];
}

static BOOL compatible(Method original, Method replacement) {
    if (!original || !replacement || !method_getImplementation(original)) return NO;
    unsigned count = method_getNumberOfArguments(original);
    if (count != method_getNumberOfArguments(replacement)) return NO;
    char left[64], right[64];
    for (unsigned i = 0; i <= count; ++i) {
        if (i == count) {
            method_getReturnType(original, left, sizeof(left));
            method_getReturnType(replacement, right, sizeof(right));
        } else {
            method_getArgumentType(original, i, left, sizeof(left));
            method_getArgumentType(replacement, i, right, sizeof(right));
        }
        if (i == 0 && strchr("@#", left[0]) && strchr("@#", right[0])) continue;
        if (left[0] == '@' && right[0] == '@') continue;
        if (strcmp(left, right)) return NO;
    }
    return YES;
}

static BOOL installFactories(void) {
    struct { Class base; Class concrete; } stores[] = {
        { CNContactStore.class, AppsimSampleContactStore.class },
        { EKEventStore.class, AppsimSampleEventStore.class },
        { PHImageManager.class, AppsimSampleImageManager.class },
        { PHCachingImageManager.class, AppsimSampleImageManager.class },
        { PHPhotoLibrary.class, AppsimSamplePhotoLibrary.class },
    };
    struct { SEL selector; IMP implementation; } constructors[] = {
        { @selector(alloc), (IMP)sampleAlloc },
        { @selector(allocWithZone:), (IMP)sampleAllocWithZone },
        { @selector(new), (IMP)sampleNew },
    };
    struct { Class base; SEL selector; } factories[] = {
        { CNContact.class, @selector(predicateForContactsWithIdentifiers:) },
        { CNContact.class, @selector(predicateForContactsMatchingName:) },
        { PHImageManager.class, @selector(defaultManager) },
        { PHPhotoLibrary.class, @selector(sharedPhotoLibrary) },
        { PHAsset.class, @selector(fetchAssetsWithOptions:) },
        { PHAsset.class, @selector(fetchAssetsWithMediaType:options:) },
        { PHAsset.class, @selector(fetchAssetsWithLocalIdentifiers:options:) },
        { PHAsset.class, @selector(fetchAssetsInAssetCollection:options:) },
        { PHAsset.class, @selector(fetchKeyAssetsInAssetCollection:options:) },
        { PHAsset.class, @selector(fetchAssetsWithBurstIdentifier:options:) },
        { PHAssetCollection.class, @selector(fetchAssetCollectionsWithType:subtype:options:) },
        { PHAssetCollection.class, @selector(fetchAssetCollectionsWithLocalIdentifiers:options:) },
        { PHAssetCollection.class, @selector(fetchAssetCollectionsContainingAsset:withType:options:) },
        { PHCollection.class, @selector(fetchCollectionsInCollectionList:options:) },
        { PHCollection.class, @selector(fetchTopLevelUserCollectionsWithOptions:) },
        { PHCollectionList.class, @selector(fetchCollectionListsWithType:subtype:options:) },
        { PHCollectionList.class, @selector(fetchCollectionListsWithLocalIdentifiers:options:) },
        { PHCollectionList.class, @selector(fetchCollectionListsContainingCollection:options:) },
        { PHAssetResource.class, @selector(assetResourcesForAsset:) },
    };
    for (size_t i = 0; i < sizeof(stores) / sizeof(*stores); ++i) {
        if (![stores[i].concrete isSubclassOfClass:stores[i].base]) return NO;
        for (size_t j = 0; j < sizeof(constructors) / sizeof(*constructors); ++j) {
            SEL name = constructors[j].selector;
            if (!compatible(class_getClassMethod(stores[i].base, name),
                            class_getClassMethod(NSObject.class, name))) return NO;
        }
    }
    for (size_t i = 0; i < sizeof(factories) / sizeof(*factories); ++i) {
        SEL name = factories[i].selector;
        if (!compatible(class_getClassMethod(factories[i].base, name),
                        class_getClassMethod(AppsimSampleFactories.class, name))) return NO;
    }

    // Only plain ARC fields exist on these zero-initialized objects. Use
    // NSObject's destruction path instead of tearing down framework resources.
    Class detached[] = {
        AppsimSampleContactStore.class, AppsimSampleContactResult.class, AppsimSamplePredicate.class,
        AppsimSampleEventStore.class, AppsimSampleCalendar.class,
        AppsimSampleEvent.class, AppsimSampleResult.class, AppsimSampleAsset.class,
        AppsimSampleImageManager.class, AppsimSamplePhotoLibrary.class, AppsimSampleChangeToken.class,
    };
    SEL plain[] = { @selector(init), NSSelectorFromString(@"dealloc"), @selector(description),
                    @selector(debugDescription), @selector(hash), @selector(isEqual:) };
    for (size_t i = 0; i < sizeof(detached) / sizeof(*detached); ++i) {
        for (size_t j = 0; j < sizeof(plain) / sizeof(*plain); ++j) {
            Method method = class_getInstanceMethod(NSObject.class, plain[j]);
            if (!method || !class_addMethod(detached[i], plain[j], method_getImplementation(method),
                                           method_getTypeEncoding(method))) return NO;
        }
    }
    for (size_t i = 0; i < sizeof(stores) / sizeof(*stores); ++i) {
        Class base = stores[i].base;
        objc_setAssociatedObject(base, &concreteKey, stores[i].concrete, OBJC_ASSOCIATION_ASSIGN);
        for (size_t j = 0; j < sizeof(constructors) / sizeof(*constructors); ++j) {
            SEL name = constructors[j].selector;
            Method method = class_getClassMethod(base, name);
            class_replaceMethod(object_getClass(base), name, constructors[j].implementation,
                                method_getTypeEncoding(method));
        }
    }
    for (size_t i = 0; i < sizeof(factories) / sizeof(*factories); ++i) {
        SEL name = factories[i].selector;
        Class base = factories[i].base;
        Method method = class_getClassMethod(AppsimSampleFactories.class, name);
        class_replaceMethod(object_getClass(base), name, method_getImplementation(method),
                            method_getTypeEncoding(class_getClassMethod(base, name)));
    }
    return YES;
}

BOOL appsim_sample_libraries_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ installed = installFactories(); });
    return installed;
}
