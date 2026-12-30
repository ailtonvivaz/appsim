#import <UIKit/UIKit.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <objc/runtime.h>

// Never instantiate a framework manager unless its constructors are all
// the injected implementations. The same app is inert without the opt-in.
static BOOL simulated(void) {
    Class factory = NSClassFromString(@"AppsimBLEFactory");
    if (!factory || !NSClassFromString(@"AppsimBLECentral") || !NSClassFromString(@"AppsimBLEAdvertiser"))
        return NO;
    SEL constructors[] = {@selector(alloc), @selector(allocWithZone:), @selector(new),
                          @selector(authorization), @selector(init), @selector(initWithDelegate:queue:),
                          @selector(initWithDelegate:queue:options:)};
    for (Class manager in @[CBCentralManager.class, CBPeripheralManager.class]) {
        for (size_t i = 0; i < sizeof constructors / sizeof *constructors; ++i) {
            Class source = i < 4 ? object_getClass(factory) : factory;
            Class target = i < 4 ? object_getClass(manager) : manager;
            Method expected = class_getInstanceMethod(source, constructors[i]);
            Method actual = class_getInstanceMethod(target, constructors[i]);
            if (!expected || !actual || method_getImplementation(expected) != method_getImplementation(actual))
                return NO;
        }
    }
    return YES;
}

// A second, short-lived central checks that callback delivery preserves
// the requested queue and that stopping it leaves the first scan intact.
static char queueKey;
@interface QueueProbe : NSObject <CBCentralManagerDelegate>
@property(nonatomic, strong) CBCentralManager *manager;
@property(nonatomic, copy) void (^completion)(BOOL);
@end

@implementation QueueProbe
- (void)start:(void (^)(BOOL))completion {
    if (!simulated()) return;
    self.completion = completion;
    dispatch_queue_t queue = dispatch_queue_create("fixture.ble", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(queue, &queueKey, &queueKey, NULL);
    self.manager = [[CBCentralManager alloc] initWithDelegate:self queue:queue];
}
- (void)finish:(BOOL)success central:(CBCentralManager *)manager {
    manager.delegate = nil;
    void (^completion)(BOOL) = self.completion;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(success); });
}
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (dispatch_get_specific(&queueKey) != &queueKey || central.state != CBManagerStatePoweredOn)
        return [self finish:NO central:central];
    [central scanForPeripheralsWithServices:nil options:nil];
}
- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary *)data RSSI:(NSNumber *)RSSI {
    [central stopScan];
    [self finish:dispatch_get_specific(&queueKey) == &queueKey && !central.isScanning central:central];
}
@end

@interface BatteryScreen : UIViewController <CBCentralManagerDelegate, CBPeripheralDelegate>
@property(nonatomic, strong) CBCentralManager *manager;
@property(nonatomic, strong) QueueProbe *probe;
@property(nonatomic, strong) CBPeripheral *peer;
@property(nonatomic, strong) CBCharacteristic *level;
@property(nonatomic, strong) CBCharacteristic *previous;
@property(nonatomic, strong) UILabel *power;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, strong) UILabel *value;
@property(nonatomic, strong) UILabel *scan;
@property(nonatomic, strong) UILabel *events;
@property(nonatomic) NSUInteger changes;
@property(nonatomic) NSUInteger discoveries;
@property(nonatomic) NSUInteger reads;
@end

@implementation BatteryScreen
- (UILabel *)label:(NSString *)name text:(NSString *)text top:(CGFloat)y {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(24, y, 320, 36)];
    label.accessibilityIdentifier = name;
    label.text = text;
    label.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:label];
    return label;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.power = [self label:@"power" text:@"Unavailable" top:80];
    self.status = [self label:@"status" text:@"Idle" top:120];
    self.value = [self label:@"value" text:@"No reading" top:160];
    self.scan = [self label:@"scan" text:@"Stopped" top:200];
    self.events = [self label:@"events" text:@"0 0 0" top:240];
    if (!simulated()) return;
    self.manager = [[CBCentralManager alloc] initWithDelegate:self queue:nil
        options:@{CBCentralManagerOptionShowPowerAlertKey:@YES}];
    CBPeripheralManager *advertiser = [CBPeripheralManager new];
    if (object_getClass(self.manager) != NSClassFromString(@"AppsimBLECentral") ||
        object_getClass(advertiser) != NSClassFromString(@"AppsimBLEAdvertiser") ||
        advertiser.state != CBManagerStateUnsupported || advertiser.isAdvertising ||
        CBCentralManager.authorization != CBManagerAuthorizationAllowedAlways) {
        self.manager = nil;
        self.status.text = @"Unsafe";
        return;
    }
    NSArray *actions = @[@"search", @"filtered", @"stop", @"cancel", @"connect",
                         @"disconnect", @"read", @"write", @"any", @"interrupt", @"queue", @"stale"];
    for (NSUInteger i = 0; i < actions.count; ++i) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(16 + (i % 2) * 170, 294 + (i / 2) * 56, 154, 48);
        button.accessibilityIdentifier = actions[i];
        [button setTitle:actions[i] forState:UIControlStateNormal];
        [button addTarget:self action:@selector(perform:) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
    }
}
- (void)refresh {
    self.scan.text = self.manager.isScanning ? @"Scanning" : @"Stopped";
    self.events.text = [NSString stringWithFormat:@"%lu %lu %lu",
        (unsigned long)self.changes, (unsigned long)self.discoveries, (unsigned long)self.reads];
}
- (void)perform:(UIButton *)button {
    if (!simulated() || object_getClass(self.manager) != NSClassFromString(@"AppsimBLECentral")) return;
    NSString *action = button.accessibilityIdentifier;
    if ([action isEqual:@"search"] || [action isEqual:@"filtered"] ||
        [action isEqual:@"any"] || [action isEqual:@"cancel"]) {
        CBUUID *uuid = [CBUUID UUIDWithString:[action isEqual:@"filtered"] ? @"180D" : @"180F"];
        [self.manager scanForPeripheralsWithServices:[action isEqual:@"any"] ? nil : @[uuid] options:nil];
        if ([action isEqual:@"cancel"]) [self.manager stopScan];
        self.status.text = self.manager.isScanning ? @"Searching" : @"Not scanning";
    } else if ([action isEqual:@"stop"]) {
        [self.manager stopScan];
    } else if ([action isEqual:@"connect"] || [action isEqual:@"interrupt"]) {
        if (!self.peer) return;
        [self.manager connectPeripheral:self.peer options:nil];
        if ([action isEqual:@"interrupt"]) [self.manager cancelPeripheralConnection:self.peer];
    } else if ([action isEqual:@"disconnect"] && self.peer) {
        [self.manager cancelPeripheralConnection:self.peer];
    } else if ([action isEqual:@"read"] && self.level) {
        [self.peer readValueForCharacteristic:self.level];
    } else if ([action isEqual:@"stale"] && self.previous) {
        [self.peer readValueForCharacteristic:self.previous];
    } else if ([action isEqual:@"queue"] && !self.probe) {
        self.probe = [QueueProbe new];
        __weak BatteryScreen *screen = self;
        [self.probe start:^(BOOL success) {
            screen.status.text = success ? @"Queue matched" : @"Wrong callback queue";
            screen.probe = nil;
            [screen refresh];
        }];
    } else if ([action isEqual:@"write"] && self.level) {
        [self.peer writeValue:[NSData dataWithBytes:"x" length:1] forCharacteristic:self.level
                        type:CBCharacteristicWriteWithResponse];
    }
    [self refresh];
}
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    ++self.changes;
    self.power.text = central.state == CBManagerStatePoweredOn ? @"On" :
        (central.state == CBManagerStatePoweredOff ? @"Off" : @"Unexpected");
    [self refresh];
}
- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary *)data RSSI:(NSNumber *)RSSI {
    CBUUID *uuid = [CBUUID UUIDWithString:@"180F"];
    BOOL valid = [NSThread isMainThread] && [peripheral isKindOfClass:CBPeripheral.class] &&
        [peripheral.name isEqual:@"appsim Battery"] && [RSSI isEqual:@(-48)] &&
        [data[CBAdvertisementDataLocalNameKey] isEqual:peripheral.name] &&
        [data[CBAdvertisementDataServiceUUIDsKey] isEqual:@[uuid]] &&
        [data[CBAdvertisementDataIsConnectable] boolValue] &&
        [central retrievePeripheralsWithIdentifiers:@[peripheral.identifier]].firstObject == peripheral &&
        (!self.peer || [self.peer.identifier isEqual:peripheral.identifier]);
    self.status.text = valid ? @"Discovered" : @"Invalid advertisement";
    if (!valid) return;
    ++self.discoveries;
    self.peer = peripheral;
    self.peer.delegate = self;
    [self refresh];
}
- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    CBUUID *uuid = [CBUUID UUIDWithString:@"180F"];
    if (peripheral != self.peer || peripheral.state != CBPeripheralStateConnected ||
        [central retrieveConnectedPeripheralsWithServices:@[uuid]].firstObject != peripheral) {
        self.status.text = @"Invalid link";
        return;
    }
    self.status.text = @"Connected";
    [peripheral discoverServices:@[uuid]];
}
- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    self.status.text = [error.domain isEqual:CBErrorDomain] && error.code == CBErrorConnectionFailed
        ? @"Connection failed" : @"Unexpected failure";
}
- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    BOOL valid = peripheral.state == CBPeripheralStateDisconnected && !peripheral.services &&
        ![central retrieveConnectedPeripheralsWithServices:@[[CBUUID UUIDWithString:@"180F"]]].count;
    if (!valid) self.status.text = @"Invalid disconnect";
    else if (!error) self.status.text = @"Disconnected";
    else self.status.text = [error.domain isEqual:CBErrorDomain] && error.code == CBErrorPeripheralDisconnected
        ? @"Link lost" : @"Unexpected failure";
    [self refresh];
}
- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    CBService *service = peripheral.services.firstObject;
    if (error || peripheral.services.count != 1 || ![service isKindOfClass:CBService.class] ||
        service.peripheral != peripheral || !service.isPrimary ||
        ![service.UUID isEqual:[CBUUID UUIDWithString:@"180F"]]) {
        self.status.text = @"Invalid service";
        return;
    }
    [peripheral discoverCharacteristics:@[[CBUUID UUIDWithString:@"2A19"]] forService:service];
}
- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service
             error:(NSError *)error {
    CBCharacteristic *level = service.characteristics.firstObject;
    if (error || service.characteristics.count != 1 || ![level isKindOfClass:CBCharacteristic.class] ||
        level.service != service || level.properties != CBCharacteristicPropertyRead ||
        ![level.UUID isEqual:[CBUUID UUIDWithString:@"2A19"]]) {
        self.status.text = @"Invalid characteristic";
        return;
    }
    self.previous = self.level;
    self.level = level;
    [peripheral readValueForCharacteristic:level];
}
- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)item
             error:(NSError *)error {
    if (error) {
        if ([error.domain isEqual:CBErrorDomain] && error.code == CBErrorInvalidHandle && item == self.previous)
            self.status.text = @"Stale handle";
        else self.status.text = [error.domain isEqual:CBErrorDomain] && error.code == CBErrorNotConnected
                ? @"Not connected" : @"Unexpected read error";
        return;
    }
    if (item.value.length != 1 || item != self.level) {
        self.status.text = @"Invalid value";
        return;
    }
    ++self.reads;
    self.value.text = [NSString stringWithFormat:@"%u%%", *(const uint8_t *)item.value.bytes];
    self.status.text = @"Read";
    [self refresh];
}
- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)item
             error:(NSError *)error {
    self.status.text = [error.domain isEqual:CBATTErrorDomain] && error.code == CBATTErrorWriteNotPermitted
        ? @"Read only" : @"Unexpected write";
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [BatteryScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface BatteryApp : UIResponder <UIApplicationDelegate>
@end
@implementation BatteryApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(BatteryApp.class));
    }
}
