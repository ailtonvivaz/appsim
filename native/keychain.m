// Process-local Security simulation. The interposition approach follows
// simless (Apache-2.0, Copyright 2026 Abacus.AI, Inc.). See NOTICE.
// The item array holds unencrypted fixture data.
#import "state_file.h"
#import <Security/Security.h>

#define K(name) ((__bridge NSString *)(name))
#define INTERPOSE(local, system) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *replacement, *original; } hook_##system = \
        {(const void *)(local), (const void *)(system)}

static const NSUInteger maxBytes = 16 * 1024 * 1024;
static NSString *const reference = @"_ref";
static AppsimStateFile *file;
static NSArray<NSDictionary *> *items;

static NSObject *storeLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static BOOL keyClass(NSDictionary *item) {
    return [item[K(kSecClass)] isEqual:K(kSecClassKey)];
}

static BOOL validClass(id value) {
    return [value isEqual:K(kSecClassGenericPassword)] ||
           [value isEqual:K(kSecClassInternetPassword)] || [value isEqual:K(kSecClassKey)];
}

static BOOL scalar(id value) {
    return [value isKindOfClass:NSString.class] || [value isKindOfClass:NSData.class] ||
           [value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSDate.class];
}

static BOOL flag(id value) {
    return [value isKindOfClass:NSNumber.class] && ([value isEqual:@YES] || [value isEqual:@NO]);
}

static BOOL positiveInteger(id value) {
    return [value isKindOfClass:NSNumber.class] &&
           CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
           [value integerValue] > 0 && [value isEqual:@([value integerValue])];
}

static BOOL validField(NSString *name, id value) {
    if (![name isKindOfClass:NSString.class] || !name.length || !scalar(value)) return NO;
    if ([name isEqual:K(kSecClass)]) return validClass(value);
    if ([name isEqual:K(kSecValueData)] || [name isEqual:K(kSecAttrGeneric)] ||
        [name isEqual:K(kSecAttrApplicationTag)]) return [value isKindOfClass:NSData.class];
    if ([name isEqual:K(kSecAttrApplicationLabel)])
        return [value isKindOfClass:NSData.class] || [value isKindOfClass:NSString.class];
    if ([name isEqual:K(kSecAttrAccount)] || [name isEqual:K(kSecAttrService)] ||
        [name isEqual:K(kSecAttrServer)] || [name isEqual:K(kSecAttrPath)] ||
        [name isEqual:K(kSecAttrProtocol)] || [name isEqual:K(kSecAttrLabel)] ||
        [name isEqual:K(kSecAttrKeyClass)] || [name isEqual:K(kSecAttrKeyType)])
        return [value isKindOfClass:NSString.class];
    if ([name isEqual:K(kSecAttrKeySizeInBits)]) return positiveInteger(value);
    if ([name isEqual:K(kSecAttrPort)])
        return [value isKindOfClass:NSNumber.class] &&
               CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
               [value isEqual:@([value unsignedShortValue])];
    if ([name isEqual:K(kSecAttrCreationDate)] || [name isEqual:K(kSecAttrModificationDate)])
        return [value isKindOfClass:NSDate.class];
    return YES;
}

// Only software key type, class and size are passed to the framework. Never
// forward token identifiers, persistent flags or access-control objects.
static id importKey(NSDictionary *item) {
    id type = item[K(kSecAttrKeyType)], kind = item[K(kSecAttrKeyClass)], data = item[K(kSecValueData)];
    if (![data isKindOfClass:NSData.class] || ![data length] || !type ||
        (![kind isEqual:K(kSecAttrKeyClassPrivate)] && ![kind isEqual:K(kSecAttrKeyClassPublic)])) return nil;
    NSDictionary *options = @{K(kSecAttrKeyType): type, K(kSecAttrKeyClass): kind};
    id key = CFBridgingRelease(SecKeyCreateWithData((__bridge CFDataRef)data,
                                                  (__bridge CFDictionaryRef)options, NULL));
    id size = item[K(kSecAttrKeySizeInBits)];
    if (key && size) {
        NSDictionary *info = CFBridgingRelease(SecKeyCopyAttributes((__bridge SecKeyRef)key));
        if (![size isEqual:info[K(kSecAttrKeySizeInBits)]]) return nil;
    }
    return key;
}

// Preserve the identity columns and persistent references of existing copies.
static NSArray *identity(NSDictionary *item) {
    NSString *type = item[K(kSecClass)];
    NSArray *fields;
    if ([type isEqual:K(kSecClassGenericPassword)])
        fields = @[K(kSecAttrAccount), K(kSecAttrService)];
    else if ([type isEqual:K(kSecClassInternetPassword)])
        fields = @[K(kSecAttrAccount), K(kSecAttrServer), K(kSecAttrPort), K(kSecAttrPath), K(kSecAttrProtocol)];
    else
        fields = @[K(kSecAttrApplicationTag), K(kSecAttrApplicationLabel), K(kSecAttrKeyClass), K(kSecAttrLabel)];
    NSMutableArray *parts = [NSMutableArray arrayWithObject:type];
    for (NSString *field in fields) [parts addObject:item[field] ?: NSNull.null];
    return [parts copy];
}

static OSStatus validateItems(NSArray *rows) {
    if (![rows isKindOfClass:NSArray.class]) return errSecParam;
    NSMutableSet *identities = [NSMutableSet new], *references = [NSMutableSet new];
    for (NSDictionary *row in rows) {
        if (![row isKindOfClass:NSDictionary.class] || !validClass(row[K(kSecClass)]) ||
            ![row[reference] isKindOfClass:NSData.class] || [row[reference] length] != 36 ||
            !row[K(kSecAttrCreationDate)] || !row[K(kSecAttrModificationDate)]) return errSecParam;
        NSString *uuid = [[NSString alloc] initWithData:row[reference] encoding:NSASCIIStringEncoding];
        if (!uuid || ![[NSUUID alloc] initWithUUIDString:uuid]) return errSecParam;
        for (NSString *field in row)
            if (!validField(field, row[field]) || [field isEqual:K(kSecValueRef)] ||
                [field isEqual:K(kSecValuePersistentRef)] || [field isEqual:K(kSecMatchLimit)] ||
                [field isEqual:K(kSecReturnData)] || [field isEqual:K(kSecReturnAttributes)] ||
                [field isEqual:K(kSecReturnRef)] || [field isEqual:K(kSecReturnPersistentRef)]) return errSecParam;
        if (keyClass(row) && !importKey(row)) return errSecParam;
        NSArray *columns = identity(row);
        if ([identities containsObject:columns] || [references containsObject:row[reference]])
            return errSecDuplicateItem;
        [identities addObject:columns];
        [references addObject:row[reference]];
    }
    return errSecSuccess;
}

// All reads and changes share the lock. Never rebuild missing items over a
// damaged file, or use a cached answer after the backing file was swapped.
static OSStatus ready(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        file = [[AppsimStateFile alloc] initWithName:@"keychain.plist" maxBytes:maxBytes];
        if (!file) return;
        if (!file.image.length) {
            items = @[];
            return;
        }
        @try {
            id rows = [NSPropertyListSerialization propertyListWithData:file.image
                options:NSPropertyListImmutable format:NULL error:NULL];
            if (validateItems(rows) == errSecSuccess) items = rows;
        } @catch (__unused NSException *failure) {
            items = nil;
        }
    });
    if (!file || ![file unchanged]) return errSecNotAvailable;
    return items ? errSecSuccess : errSecDecode;
}

static OSStatus commit(NSArray *candidate) {
    OSStatus status = validateItems(candidate);
    if (status) return status;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:candidate
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data.length || data.length > maxBytes || ![file publish:data]) return errSecNotAvailable;
    items = [candidate copy];
    return errSecSuccess;
}

typedef NS_ENUM(int, Purpose) { Query, Insert, Change };

// Access groups, protection and authentication controls have no host-side
// meaning in a simulated instance. They never become persisted attributes.
static NSMutableDictionary *attributes(NSDictionary *input, Purpose purpose) {
    if (![input isKindOfClass:NSDictionary.class]) return nil;
    NSSet *ignored = [NSSet setWithArray:@[K(kSecAttrAccessGroup), K(kSecAttrAccessible),
        K(kSecAttrSynchronizable), K(kSecUseDataProtectionKeychain), K(kSecAttrIsPermanent),
        K(kSecAttrTokenID), K(kSecUseAuthenticationUI), K(kSecUseAuthenticationContext),
        K(kSecUseOperationPrompt), K(kSecAttrAccessControl)]];
    NSArray *flags = @[K(kSecReturnData), K(kSecReturnAttributes), K(kSecReturnRef), K(kSecReturnPersistentRef)];
    NSMutableDictionary *result = [NSMutableDictionary new];
    for (NSString *field in input) {
        if (![field isKindOfClass:NSString.class] || [field isEqual:reference]) return nil;
        id value = input[field];
        if ([ignored containsObject:field] || [field isEqual:K(kSecValueRef)]) continue;
        if ([flags containsObject:field]) {
            if (purpose == Change || !flag(value)) return nil;
            continue;
        }
        if ([field isEqual:K(kSecMatchLimit)]) {
            if (purpose != Query || (!positiveInteger(value) && ![value isEqual:K(kSecMatchLimitOne)] &&
                                    ![value isEqual:K(kSecMatchLimitAll)])) return nil;
            continue;
        }
        if ([field isEqual:K(kSecValuePersistentRef)]) {
            if (purpose != Query || ![value isKindOfClass:NSData.class] || ![value length]) return nil;
            result[reference] = [value copy];
            continue;
        }
        if (!validField(field, value)) return nil;
        if (purpose == Change && ([field isEqual:K(kSecClass)] || [field isEqual:K(kSecAttrCreationDate)] ||
                                  [field isEqual:K(kSecAttrModificationDate)])) return nil;
        // Legacy callers reuse their add dictionary to locate an item.
        if (purpose == Query && [field isEqual:K(kSecValueData)]) continue;
        result[field] = [value copy];
    }
    id ref = input[K(kSecValueRef)];
    if (ref) {
        if (CFGetTypeID((__bridge CFTypeRef)ref) != SecKeyGetTypeID() || result[K(kSecValueData)] ||
            (result[K(kSecClass)] && !keyClass(result))) return nil;
        SecKeyRef key = (__bridge SecKeyRef)ref;
        NSData *data = CFBridgingRelease(SecKeyCopyExternalRepresentation(key, NULL));
        NSDictionary *info = CFBridgingRelease(SecKeyCopyAttributes(key));
        if (!data || !info) return nil;
        result[K(kSecClass)] = K(kSecClassKey);
        result[K(kSecValueData)] = data;
        for (NSString *field in @[K(kSecAttrKeyType), K(kSecAttrKeyClass),
                                   K(kSecAttrKeySizeInBits), K(kSecAttrApplicationLabel)]) {
            if (!result[field] && scalar(info[field])) result[field] = [info[field] copy];
        }
    }
    if (purpose == Change) return result.count ? result : nil;
    return result[K(kSecClass)] || result[reference] ? result : nil;
}

static NSDictionary *newItem(NSDictionary *input) {
    NSMutableDictionary *row = attributes(input, Insert);
    if (!row) return nil;
    row[reference] = [NSUUID.UUID.UUIDString dataUsingEncoding:NSUTF8StringEncoding];
    row[K(kSecAttrCreationDate)] = row[K(kSecAttrModificationDate)] = NSDate.date;
    return [row copy];
}

static BOOL matches(NSDictionary *row, NSDictionary *criteria) {
    for (NSString *field in criteria)
        if (![row[field] isEqual:criteria[field]]) return NO;
    return YES;
}

static id resultFor(NSDictionary *row, NSDictionary *query) {
    BOOL data = [query[K(kSecReturnData)] boolValue], attrs = [query[K(kSecReturnAttributes)] boolValue];
    BOOL persistent = [query[K(kSecReturnPersistentRef)] boolValue], ref = [query[K(kSecReturnRef)] boolValue];
    id key = ref && keyClass(row) ? importKey(row) : nil;
    if (data + attrs + persistent + ref <= 1) {
        if (data) return row[K(kSecValueData)] ?: NSData.data;
        if (persistent) return row[reference];
        if (!attrs) return key;
    }
    NSMutableDictionary *result = attrs ? [row mutableCopy] : [NSMutableDictionary new];
    [result removeObjectForKey:reference];
    if (!data) [result removeObjectForKey:K(kSecValueData)];
    else result[K(kSecValueData)] = row[K(kSecValueData)] ?: NSData.data;
    if (persistent) result[K(kSecValuePersistentRef)] = row[reference];
    if (key) result[K(kSecValueRef)] = key;
    return [result copy];
}

static OSStatus addItem(CFDictionaryRef raw, CFTypeRef *output) {
    if (output) *output = NULL;
    @synchronized(storeLock()) {
        OSStatus status = ready();
        if (status) return status;
        NSDictionary *input = (__bridge NSDictionary *)raw;
        NSDictionary *row = newItem(input);
        if (!row) return errSecParam;
        status = commit([items arrayByAddingObject:row]);
        if (!status && output) *output = CFBridgingRetain(resultFor(row, input));
        return status;
    }
}

static OSStatus findItems(CFDictionaryRef raw, CFTypeRef *output) {
    if (output) *output = NULL;
    @synchronized(storeLock()) {
        OSStatus status = ready();
        if (status) return status;
        NSDictionary *query = (__bridge NSDictionary *)raw;
        NSDictionary *criteria = attributes(query, Query);
        if (!criteria) return errSecParam;
        id limit = query[K(kSecMatchLimit)];
        NSUInteger count = [limit isEqual:K(kSecMatchLimitAll)] ? NSUIntegerMax :
            [limit isKindOfClass:NSNumber.class] ? [limit unsignedIntegerValue] : 1;
        NSMutableArray *results = [NSMutableArray new];
        NSUInteger found = 0;
        for (NSDictionary *row in items) {
            if (!matches(row, criteria)) continue;
            if (!output) return errSecSuccess;
            id result = resultFor(row, query);
            if (result) [results addObject:result];
            if (++found == count) break;
        }
        if (!found) return errSecItemNotFound;
        *output = CFBridgingRetain(count == 1 ? results.firstObject : [results copy]);
        return errSecSuccess;
    }
}

static OSStatus modifyItems(CFDictionaryRef raw, CFDictionaryRef changes, BOOL remove) {
    @synchronized(storeLock()) {
        OSStatus status = ready();
        if (status) return status;
        NSDictionary *criteria = attributes((__bridge NSDictionary *)raw, Query);
        NSDictionary *patch = remove ? nil : attributes((__bridge NSDictionary *)changes, Change);
        if (!criteria || (!remove && !patch)) return errSecParam;
        NSMutableArray *candidate = [NSMutableArray new];
        BOOL found = NO;
        for (NSDictionary *row in items) {
            if (!matches(row, criteria)) {
                [candidate addObject:row];
                continue;
            }
            found = YES;
            if (remove) continue;
            if (keyClass(patch) && !keyClass(row)) return errSecParam;
            NSMutableDictionary *next = [row mutableCopy];
            [next addEntriesFromDictionary:patch];
            next[K(kSecAttrModificationDate)] = NSDate.date;
            [candidate addObject:[next copy]];
        }
        return found ? commit(candidate) : errSecItemNotFound;
    }
}

static OSStatus updateItems(CFDictionaryRef query, CFDictionaryRef changes) {
    return modifyItems(query, changes, NO);
}

static OSStatus deleteItems(CFDictionaryRef query) {
    return modifyItems(query, NULL, YES);
}

INTERPOSE(addItem, SecItemAdd);
INTERPOSE(findItems, SecItemCopyMatching);
INTERPOSE(updateItems, SecItemUpdate);
INTERPOSE(deleteItems, SecItemDelete);

static NSDictionary *keyItem(NSDictionary *options, NSDictionary *attributes, id key, NSString *kind) {
    if (!key) return nil;
    NSMutableDictionary *fields = [options mutableCopy];
    [fields removeObjectForKey:K(kSecPrivateKeyAttrs)];
    [fields removeObjectForKey:K(kSecPublicKeyAttrs)];
    [fields addEntriesFromDictionary:attributes];
    fields[K(kSecClass)] = K(kSecClassKey);
    fields[K(kSecAttrKeyClass)] = kind;
    fields[K(kSecValueRef)] = key;
    return newItem(fields);
}

static OSStatus storeKeys(NSDictionary *options, id key, BOOL savePrivate, BOOL savePublic) {
    @synchronized(storeLock()) {
        OSStatus status = ready();
        if (status) return status;
        NSMutableArray *candidate = [items mutableCopy];
        if (savePrivate) {
            NSDictionary *row = keyItem(options, options[K(kSecPrivateKeyAttrs)] ?: @{},
                                        key, K(kSecAttrKeyClassPrivate));
            if (!row) return errSecParam;
            [candidate addObject:row];
        }
        if (savePublic) {
            id publicKey = CFBridgingRelease(SecKeyCopyPublicKey((__bridge SecKeyRef)key));
            NSDictionary *row = keyItem(options, options[K(kSecPublicKeyAttrs)], publicKey, K(kSecAttrKeyClassPublic));
            if (!row) return errSecParam;
            [candidate addObject:row];
        }
        return commit(candidate);
    }
}

static SecKeyRef keyFailure(OSStatus status, CFErrorRef *error) {
    if (error) *error = CFErrorCreate(NULL, kCFErrorDomainOSStatus, status, NULL);
    return NULL;
}

static SecKeyRef generateKey(CFDictionaryRef raw, CFErrorRef *error) {
    if (error) *error = NULL;
    NSDictionary *options = (__bridge NSDictionary *)raw;
    if (![options isKindOfClass:NSDictionary.class]) return keyFailure(errSecParam, error);
    NSDictionary *private = options[K(kSecPrivateKeyAttrs)] ?: @{};
    NSDictionary *public = options[K(kSecPublicKeyAttrs)] ?: @{};
    for (NSDictionary *scope in @[options, private, public]) {
        if (![scope isKindOfClass:NSDictionary.class]) return keyFailure(errSecParam, error);
        id permanent = scope[K(kSecAttrIsPermanent)];
        if (permanent && !flag(permanent)) return keyFailure(errSecParam, error);
    }
    BOOL savePrivate = [options[K(kSecAttrIsPermanent)] boolValue] || [private[K(kSecAttrIsPermanent)] boolValue];
    BOOL savePublic = [public[K(kSecAttrIsPermanent)] boolValue];
    id type = options[K(kSecAttrKeyType)], size = options[K(kSecAttrKeySizeInBits)];
    if (savePrivate || savePublic || options[K(kSecAttrTokenID)]) {
        type = type ?: K(kSecAttrKeyTypeECSECPrimeRandom);
        size = size ?: @256;
    }
    if (![type isKindOfClass:NSString.class] || ![type length] || (size && !positiveInteger(size)))
        return keyFailure(errSecParam, error);

    // Calls from the interposing image resolve to the SDK implementation.
    // Generate in memory even for a token request. Only our local transaction
    // can make a key persistent, including when both halves were requested.
    NSMutableDictionary *software = [@{K(kSecAttrKeyType): type} mutableCopy];
    if (size) software[K(kSecAttrKeySizeInBits)] = size;
    id key = CFBridgingRelease(SecKeyCreateRandomKey((__bridge CFDictionaryRef)software, NULL));
    if (!key) return keyFailure(errSecParam, error);
    if (savePrivate || savePublic) {
        OSStatus status = storeKeys(options, key, savePrivate, savePublic);
        if (status) return keyFailure(status, error);
    }
    return (SecKeyRef)CFBridgingRetain(key);
}

INTERPOSE(generateKey, SecKeyCreateRandomKey);
