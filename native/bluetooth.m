#import "bluetooth.h"
#import <CoreBluetooth/CoreBluetooth.h>
#import <objc/runtime.h>

// All managers in one app generation share one radio, with a separate
// connection, service hierarchy and callback queue per manager. No original
// manager initializer, authorization query or radio operation is invoked.
@class AppsimBLECentral, AppsimBLEPeer;
static NSObject *gate;
static NSHashTable<AppsimBLECentral *> *centrals;
static NSUUID *identifier;
static CBUUID *batteryService, *batteryLevel;
static BOOL installed, powered = YES;
static uint8_t battery = 75;
static uint64_t discoveries, reads;

static NSError *failure(CBError code) {
    return [NSError errorWithDomain:CBErrorDomain code:code userInfo:nil];
}

static BOOL matches(NSArray<CBUUID *> *filter, CBUUID *uuid) {
    return !filter.count || [filter containsObject:uuid];
}

// Genuine subclasses keep ObjC type checks and Swift delegate casts intact.
// The synthetic attributes own their values, with weak back references.
@interface AppsimBLELevel : CBCharacteristic
@property(weak) CBService *owner;
@property(copy) NSData *sample;
@end

@implementation AppsimBLELevel
- (CBUUID *)UUID { return batteryLevel; }
- (CBService *)service { return self.owner; }
- (CBCharacteristicProperties)properties { return CBCharacteristicPropertyRead; }
- (NSData *)value { return self.sample; }
- (NSArray *)descriptors { return @[]; }
- (BOOL)isNotifying { return NO; }
- (BOOL)isBroadcasted { return NO; }
@end

@interface AppsimBLEService : CBService
@property(weak) CBPeripheral *owner;
@property(copy) NSArray<AppsimBLELevel *> *levels;
@end

@implementation AppsimBLEService
- (CBUUID *)UUID { return batteryService; }
- (CBPeripheral *)peripheral { return self.owner; }
- (BOOL)isPrimary { return YES; }
- (NSArray *)includedServices { return @[]; }
- (NSArray *)characteristics { return self.levels; }
@end

@interface AppsimBLEPeer : CBPeripheral
@property(weak) AppsimBLECentral *owner;
@property(weak) id<CBPeripheralDelegate> listener;
@property(strong) dispatch_queue_t callbacks;
@property CBPeripheralState link;
@property(copy) NSArray<AppsimBLEService *> *catalog;
@property uint64_t epoch;
@end

@interface AppsimBLECentral : CBCentralManager
@property(weak) id<CBCentralManagerDelegate> listener;
@property(strong) dispatch_queue_t callbacks;
@property(strong) AppsimBLEPeer *peer;
@property BOOL observing;
@property uint64_t scanEpoch;
- (void)notifyState;
- (void)disconnect:(NSError *)error;
@end

// Prepare GATT responses while the link is stable, then run app code
// outside the lock. Disconnects invalidate all pending work for that link.
typedef dispatch_block_t (^Prepare)(id<CBPeripheralDelegate>, NSError *);

@implementation AppsimBLEPeer
- (id)copyWithZone:(NSZone *)zone { return self; }
- (NSUUID *)identifier { return identifier; }
- (NSString *)name { return @"appsim Battery"; }
- (NSNumber *)RSSI { return @(-48); }
- (CBPeripheralState)state { return self.owner ? self.link : CBPeripheralStateDisconnected; }
- (NSArray *)services { return self.owner ? self.catalog : nil; }
- (BOOL)canSendWriteWithoutResponse { return NO; }
- (BOOL)ancsAuthorized { return NO; }
- (id<CBPeripheralDelegate>)delegate { return self.listener; }
- (void)setDelegate:(id<CBPeripheralDelegate>)delegate { self.listener = delegate; }

- (void)enqueue:(Prepare)prepare {
    @synchronized (gate) {
        uint64_t epoch = self.epoch;
        BOOL connected = self.state == CBPeripheralStateConnected;
        dispatch_async(self.callbacks, ^{
            dispatch_block_t deliver;
            @synchronized (gate) {
                if (epoch != self.epoch) return;
                BOOL valid = connected && self.state == CBPeripheralStateConnected;
                deliver = prepare(self.listener, valid ? nil : failure(CBErrorNotConnected));
            }
            if (deliver) deliver();
        });
    }
}

- (void)discoverServices:(NSArray<CBUUID *> *)filter {
    BOOL match = matches(filter, batteryService);
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        if (!error) {
            if (match) {
                AppsimBLEService *service = self.catalog.firstObject ?:
                    class_createInstance(AppsimBLEService.class, 0);
                service.owner = self;
                self.catalog = @[service];
            } else if (!self.catalog) {
                self.catalog = @[];
            }
        }
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didDiscoverServices:)])
                [delegate peripheral:self didDiscoverServices:error];
        };
    }];
}

- (void)discoverCharacteristics:(NSArray<CBUUID *> *)filter forService:(CBService *)service {
    BOOL match = matches(filter, batteryLevel);
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        AppsimBLEService *item = self.catalog.firstObject;
        if (!error && (!item || item != service)) error = failure(CBErrorInvalidHandle);
        if (!error) {
            if (match) {
                AppsimBLELevel *level = item.levels.firstObject ?:
                    class_createInstance(AppsimBLELevel.class, 0);
                level.owner = item;
                item.levels = @[level];
            } else if (!item.levels) {
                item.levels = @[];
            }
        }
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didDiscoverCharacteristicsForService:error:)])
                [delegate peripheral:self didDiscoverCharacteristicsForService:service error:error];
        };
    }];
}

- (void)readValueForCharacteristic:(CBCharacteristic *)characteristic {
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        AppsimBLELevel *item = self.catalog.firstObject.levels.firstObject;
        if (!error && (!item || item != characteristic)) error = failure(CBErrorInvalidHandle);
        if (!error) {
            item.sample = [NSData dataWithBytes:&battery length:1];
            ++reads;
        }
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didUpdateValueForCharacteristic:error:)])
                [delegate peripheral:self didUpdateValueForCharacteristic:characteristic error:error];
        };
    }];
}

- (void)readRSSI {
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didReadRSSI:error:)])
                [delegate peripheral:self didReadRSSI:@(-48) error:error];
        };
    }];
}

- (void)discoverIncludedServices:(NSArray *)filter forService:(CBService *)service {
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        if (!error && service != self.catalog.firstObject) error = failure(CBErrorInvalidHandle);
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didDiscoverIncludedServicesForService:error:)])
                [delegate peripheral:self didDiscoverIncludedServicesForService:service error:error];
        };
    }];
}

- (void)discoverDescriptorsForCharacteristic:(CBCharacteristic *)item {
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        if (!error && item != self.catalog.firstObject.levels.firstObject)
            error = failure(CBErrorInvalidHandle);
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didDiscoverDescriptorsForCharacteristic:error:)])
                [delegate peripheral:self didDiscoverDescriptorsForCharacteristic:item error:error];
        };
    }];
}

- (NSUInteger)maximumWriteValueLengthForType:(CBCharacteristicWriteType)type { return 0; }
- (void)writeValue:(NSData *)data forCharacteristic:(CBCharacteristic *)item
              type:(CBCharacteristicWriteType)type {
    if (type != CBCharacteristicWriteWithResponse) return;
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        error = error ?: [NSError errorWithDomain:CBATTErrorDomain code:CBATTErrorWriteNotPermitted userInfo:nil];
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didWriteValueForCharacteristic:error:)])
                [delegate peripheral:self didWriteValueForCharacteristic:item error:error];
        };
    }];
}
- (void)setNotifyValue:(BOOL)enabled forCharacteristic:(CBCharacteristic *)item {
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        error = error ?: failure(CBErrorOperationNotSupported);
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didUpdateNotificationStateForCharacteristic:error:)])
                [delegate peripheral:self didUpdateNotificationStateForCharacteristic:item error:error];
        };
    }];
}
- (void)openL2CAPChannel:(CBL2CAPPSM)psm {
    [self enqueue:^dispatch_block_t(id<CBPeripheralDelegate> delegate, NSError *error) {
        return ^{
            if ([delegate respondsToSelector:@selector(peripheral:didOpenL2CAPChannel:error:)])
                [delegate peripheral:self didOpenL2CAPChannel:nil error:error ?: failure(CBErrorOperationNotSupported)];
        };
    }];
}
- (void)readValueForDescriptor:(CBDescriptor *)descriptor {}
- (void)writeValue:(NSData *)data forDescriptor:(CBDescriptor *)descriptor {}
- (void)startChannelSoundingSession:(id)configuration {}
- (void)cancelChannelSoundingSession {}
@end

@implementation AppsimBLECentral
- (CBManagerState)state {
    @synchronized (gate) {
        return powered ? CBManagerStatePoweredOn : CBManagerStatePoweredOff;
    }
}
- (CBManagerAuthorization)authorization { return CBManagerAuthorizationAllowedAlways; }
- (BOOL)isScanning { return self.observing; }
- (id<CBCentralManagerDelegate>)delegate { return self.listener; }
- (void)setDelegate:(id<CBCentralManagerDelegate>)delegate {
    @synchronized (gate) {
        if (self.listener == delegate) return;
        self.listener = delegate;
        if (delegate) [self notifyState];
    }
}
- (void)notifyState {
    __weak id<CBCentralManagerDelegate> weakDelegate = self.listener;
    dispatch_async(self.callbacks, ^{
        id<CBCentralManagerDelegate> delegate = weakDelegate;
        if (delegate == self.listener && [delegate respondsToSelector:@selector(centralManagerDidUpdateState:)])
            [delegate centralManagerDidUpdateState:self];
    });
}

- (NSArray *)retrievePeripheralsWithIdentifiers:(NSArray<NSUUID *> *)identifiers {
    return [identifiers containsObject:identifier] ? @[self.peer] : @[];
}
- (NSArray *)retrieveConnectedPeripheralsWithServices:(NSArray<CBUUID *> *)services {
    return self.peer.link == CBPeripheralStateConnected && [services containsObject:batteryService]
        ? @[self.peer] : @[];
}
- (void)registerForConnectionEventsWithOptions:(NSDictionary *)options {}

- (void)scanForPeripheralsWithServices:(NSArray<CBUUID *> *)filter options:(NSDictionary *)options {
    BOOL match = matches(filter, batteryService);
    @synchronized (gate) {
        uint64_t epoch = ++self.scanEpoch;
        self.observing = powered;
        if (!powered || !match) return;
        // A single deterministic advertisement per matching scan. No timer
        // and no duplicate stream, even when requested in scan options.
        dispatch_async(self.callbacks, ^{
            id<CBCentralManagerDelegate> delegate = self.listener;
            if (![delegate respondsToSelector:@selector(centralManager:didDiscoverPeripheral:advertisementData:RSSI:)])
                return;
            @synchronized (gate) {
                if (epoch != self.scanEpoch || !self.observing) return;
                ++discoveries;
            }
            NSDictionary *advertisement = @{CBAdvertisementDataLocalNameKey:self.peer.name,
                CBAdvertisementDataServiceUUIDsKey:@[batteryService], CBAdvertisementDataIsConnectable:@YES};
            [delegate centralManager:self didDiscoverPeripheral:self.peer
                   advertisementData:advertisement RSSI:@(-48)];
        });
    }
}
- (void)stopScan {
    @synchronized (gate) {
        ++self.scanEpoch;
        self.observing = NO;
    }
}
- (void)connectPeripheral:(CBPeripheral *)peripheral options:(NSDictionary *)options {
    @synchronized (gate) {
        if (peripheral != self.peer || !powered) {
            NSError *error = failure(powered ? CBErrorUnknownDevice : CBErrorConnectionFailed);
            dispatch_async(self.callbacks, ^{
                id<CBCentralManagerDelegate> delegate = self.listener;
                if ([delegate respondsToSelector:@selector(centralManager:didFailToConnectPeripheral:error:)])
                    [delegate centralManager:self didFailToConnectPeripheral:peripheral error:error];
            });
            return;
        }
        if (self.peer.link != CBPeripheralStateDisconnected) return;
        self.peer.link = CBPeripheralStateConnecting;
        uint64_t epoch = ++self.peer.epoch;
        dispatch_async(self.callbacks, ^{
            @synchronized (gate) {
                if (epoch != self.peer.epoch) return;
                self.peer.link = CBPeripheralStateConnected;
            }
            id<CBCentralManagerDelegate> delegate = self.listener;
            if ([delegate respondsToSelector:@selector(centralManager:didConnectPeripheral:)])
                [delegate centralManager:self didConnectPeripheral:self.peer];
        });
    }
}
- (void)cancelPeripheralConnection:(CBPeripheral *)peripheral {
    if (peripheral == self.peer) [self disconnect:nil];
}
- (void)disconnect:(NSError *)error {
    @synchronized (gate) {
        if (self.peer.link == CBPeripheralStateDisconnected) return;
        ++self.peer.epoch;
        self.peer.link = CBPeripheralStateDisconnected;
        self.peer.catalog = nil;
        CFAbsoluteTime timestamp = CFAbsoluteTimeGetCurrent();
        dispatch_async(self.callbacks, ^{
            id<CBCentralManagerDelegate> delegate = self.listener;
            if ([delegate respondsToSelector:@selector(centralManager:didDisconnectPeripheral:timestamp:isReconnecting:error:)])
                [delegate centralManager:self didDisconnectPeripheral:self.peer
                               timestamp:timestamp isReconnecting:NO error:error];
            else if ([delegate respondsToSelector:@selector(centralManager:didDisconnectPeripheral:error:)])
                [delegate centralManager:self didDisconnectPeripheral:self.peer error:error];
        });
    }
}
@end

// Advertising is outside the simulated central role. Even an app creating
// both manager types must never initialize a host peripheral manager.
@interface AppsimBLEAdvertiser : CBPeripheralManager
@property(weak) id<CBPeripheralManagerDelegate> listener;
@property(strong) dispatch_queue_t callbacks;
@end

@implementation AppsimBLEAdvertiser
- (CBManagerState)state { return CBManagerStateUnsupported; }
- (CBManagerAuthorization)authorization { return CBManagerAuthorizationAllowedAlways; }
- (BOOL)isAdvertising { return NO; }
- (id<CBPeripheralManagerDelegate>)delegate { return self.listener; }
- (void)setDelegate:(id<CBPeripheralManagerDelegate>)delegate {
    self.listener = delegate;
    if (!delegate) return;
    dispatch_async(self.callbacks, ^{
        id<CBPeripheralManagerDelegate> listener = self.listener;
        if ([listener respondsToSelector:@selector(peripheralManagerDidUpdateState:)])
            [listener peripheralManagerDidUpdateState:self];
    });
}
- (void)startAdvertising:(NSDictionary *)data {
    dispatch_async(self.callbacks, ^{
        id<CBPeripheralManagerDelegate> delegate = self.listener;
        if ([delegate respondsToSelector:@selector(peripheralManagerDidStartAdvertising:error:)])
            [delegate peripheralManagerDidStartAdvertising:self error:failure(CBErrorOperationNotSupported)];
    });
}
- (void)stopAdvertising {}
- (void)addService:(CBMutableService *)service {}
- (void)removeService:(CBMutableService *)service {}
- (void)removeAllServices {}
- (void)setDesiredConnectionLatency:(CBPeripheralManagerConnectionLatency)latency forCentral:(CBCentral *)central {}
- (void)respondToRequest:(CBATTRequest *)request withResult:(CBATTError)result {}
- (BOOL)updateValue:(NSData *)value forCharacteristic:(CBMutableCharacteristic *)item
 onSubscribedCentrals:(NSArray *)centrals { return NO; }
- (void)publishL2CAPChannelWithEncryption:(BOOL)required {}
- (void)unpublishL2CAPChannel:(CBL2CAPPSM)psm {}
@end

// Install these selectors only on the two framework managers. The compiler
// supplies the +1 conventions for alloc/new/init, including Swift callers.
@interface AppsimBLEFactory : NSObject
@end

@implementation AppsimBLEFactory
+ (instancetype)allocWithZone:(NSZone *)zone {
    Class type = self;
    if (type == CBCentralManager.class || type == AppsimBLECentral.class)
        return class_createInstance(AppsimBLECentral.class, 0);
    if (type == CBPeripheralManager.class || type == AppsimBLEAdvertiser.class)
        return class_createInstance(AppsimBLEAdvertiser.class, 0);
    // User subclasses have unknown ivar layouts. Do not substitute an
    // unrelated subclass or allow an initializer to reach a real manager.
    return nil;
}
+ (instancetype)alloc { return [self allocWithZone:NULL]; }
+ (instancetype)new { return [[self alloc] init]; }
+ (CBManagerAuthorization)authorization { return CBManagerAuthorizationAllowedAlways; }
+ (NSInteger)authorizationStatus { return CBManagerAuthorizationAllowedAlways; }
+ (BOOL)supportsFeatures:(NSUInteger)features { return NO; }
- (instancetype)initWithDelegate:(id)delegate queue:(dispatch_queue_t)queue options:(NSDictionary *)options {
    // Keep the caller's queue context and preserve delegate order even
    // when the specified target queue permits concurrent work.
    dispatch_queue_t callbacks = queue
        ? dispatch_queue_create_with_target("appsim.ble.callbacks", DISPATCH_QUEUE_SERIAL, queue)
        : dispatch_get_main_queue();
    if (object_getClass(self) == AppsimBLECentral.class) {
        AppsimBLECentral *central = (id)self;
        central.callbacks = callbacks;
        central.peer = class_createInstance(AppsimBLEPeer.class, 0);
        central.peer.owner = central;
        central.peer.callbacks = callbacks;
        @synchronized (gate) {
            [centrals addObject:central];
            central.delegate = delegate;
        }
    } else if (object_getClass(self) == AppsimBLEAdvertiser.class) {
        AppsimBLEAdvertiser *manager = (id)self;
        manager.callbacks = callbacks;
        manager.delegate = delegate;
    } else {
        return nil;
    }
    return self;
}
- (instancetype)initWithDelegate:(id)delegate queue:(dispatch_queue_t)queue {
    return [self initWithDelegate:delegate queue:queue options:nil];
}
- (instancetype)init { return [self initWithDelegate:nil queue:nil options:nil]; }
@end

static BOOL replace(Class target, Class source, SEL selector, BOOL optional) {
    Method original = class_getInstanceMethod(target, selector);
    if (!original) return optional;
    Method substitute = class_getInstanceMethod(source, selector);
    if (!substitute || method_getNumberOfArguments(original) != method_getNumberOfArguments(substitute))
        return NO;
    for (unsigned index = 0; index <= method_getNumberOfArguments(original); ++index) {
        char actual[128], expected[128];
        if (index == 0) {
            method_getReturnType(original, actual, sizeof actual);
            method_getReturnType(substitute, expected, sizeof expected);
        } else {
            method_getArgumentType(original, index - 1, actual, sizeof actual);
            method_getArgumentType(substitute, index - 1, expected, sizeof expected);
        }
        if (actual[0] == '@' && expected[0] == '@') continue;
        if (index == 1 && actual[0] == '#' && expected[0] == '@') continue;
        if (index == 0 && actual[0] == 'c' && expected[0] == 'B') continue;
        if (strcmp(actual, expected)) return NO;
    }
    IMP replacement = method_getImplementation(substitute);
    class_replaceMethod(target, selector, replacement, method_getTypeEncoding(original));
    return class_getMethodImplementation(target, selector) == replacement;
}

static BOOL install(void) {
    gate = [NSObject new];
    centrals = [NSHashTable weakObjectsHashTable];
    identifier = [[NSUUID alloc] initWithUUIDString:@"0000180F-0000-4000-8000-000000002A19"];
    batteryService = [CBUUID UUIDWithString:@"180F"];
    batteryLevel = [CBUUID UUIDWithString:@"2A19"];
    if (!identifier || !batteryService || !batteryLevel) return NO;
    // No framework constructor has run. Bypass the framework destructor and
    // identity methods too. NSObject still destroys ARC-owned properties.
    SEL plain[] = {NSSelectorFromString(@"dealloc"), @selector(hash), @selector(isEqual:),
                   @selector(description), @selector(debugDescription)};
    for (Class type in @[AppsimBLECentral.class, AppsimBLEAdvertiser.class, AppsimBLEPeer.class,
                         AppsimBLEService.class, AppsimBLELevel.class]) {
        for (size_t i = 0; i < sizeof plain / sizeof *plain; ++i) {
            Method method = class_getInstanceMethod(NSObject.class, plain[i]);
            if (!method || !class_addMethod(type, plain[i], method_getImplementation(method),
                                            method_getTypeEncoding(method))) return NO;
        }
    }
    Class source = AppsimBLEFactory.class, factory = object_getClass(source);
    if (!replace(object_getClass(CBManager.class), factory, @selector(authorization), NO) ||
        !replace(object_getClass(CBCentralManager.class), factory, @selector(supportsFeatures:), YES) ||
        !replace(object_getClass(CBPeripheralManager.class), factory, @selector(authorizationStatus), YES))
        return NO;
    for (Class type in @[CBCentralManager.class, CBPeripheralManager.class]) {
        Class meta = object_getClass(type);
        if (!replace(meta, factory, @selector(authorization), NO) ||
            !replace(meta, factory, @selector(allocWithZone:), NO) ||
            !replace(meta, factory, @selector(alloc), NO) ||
            !replace(meta, factory, @selector(new), NO) ||
            !replace(type, source, @selector(init), NO) ||
            !replace(type, source, @selector(initWithDelegate:queue:), NO) ||
            !replace(type, source, @selector(initWithDelegate:queue:options:), NO)) return NO;
    }
    return YES;
}

BOOL appsim_bluetooth_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ installed = install(); });
    return installed;
}

NSDictionary *appsim_bluetooth_command(NSDictionary *request) {
    NSString *cmd = request[@"cmd"];
    BOOL update = [cmd isEqual:@"set_bluetooth"];
    if (!update && ![cmd isEqual:@"bluetooth"]) return nil;
    if (!installed) return @{@"error":@"unsupported"};
    @synchronized (gate) {
        if (!update) {
            BOOL scanning = NO, connected = NO;
            for (AppsimBLECentral *manager in centrals.allObjects) {
                scanning |= manager.observing;
                connected |= manager.peer.link == CBPeripheralStateConnected;
            }
            return @{@"state":powered ? @"powered_on" : @"powered_off", @"battery":@(battery),
                @"scanning":@(scanning), @"connected":@(connected),
                @"discoveries":@(discoveries), @"reads":@(reads)};
        }
        NSString *state = request[@"state"];
        NSNumber *level = request[@"battery"];
        if ((!level && !state) ||
            (state && ![state isEqual:@"powered_off"] && ![state isEqual:@"powered_on"]) ||
            (level && (![level isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)level) == CFBooleanGetTypeID() ||
                CFNumberIsFloatType((__bridge CFNumberRef)level) || level.unsignedLongLongValue > 100)))
            return @{@"error":@"invalid_request"};
        if (level) battery = level.unsignedCharValue;
        if (state && powered != [state isEqual:@"powered_on"]) {
            powered = !powered;
            for (AppsimBLECentral *manager in centrals.allObjects) {
                if (!powered) {
                    [manager stopScan];
                    [manager disconnect:failure(CBErrorPeripheralDisconnected)];
                }
                [manager notifyState];
            }
        }
        return @{@"dispatched":@YES};
    }
}
