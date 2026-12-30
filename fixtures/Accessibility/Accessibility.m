#import <UIKit/UIKit.h>

@interface PrivateField : UITextField
@end
@implementation PrivateField
- (NSString *)accessibilityValue { return @"secure-value-canary"; }
@end

// One accessible control owns two visible touch targets. Its children must
// stay private even when an observer requests identified layout groups.
@interface AdjustableRow : UIView
- (instancetype)initWithFrame:(CGRect)frame readout:(UILabel *)readout;
@end
@implementation AdjustableRow {
    UILabel *_readout;
    NSInteger _count;
}

- (instancetype)initWithFrame:(CGRect)frame readout:(UILabel *)readout {
    if ((self = [super initWithFrame:frame])) {
        self.isAccessibilityElement = YES;
        self.accessibilityIdentifier = @"adjustable-row";
        self.accessibilityLabel = @"Adjust count";
        self.accessibilityTraits = UIAccessibilityTraitAdjustable;
        _readout = readout;
        [self updateCount:0];

        CGFloat width = CGRectGetWidth(self.bounds) / 2;
        for (int index = 0; index < 2; index++) {
            UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
            button.frame = CGRectMake(index * width, 0, width, CGRectGetHeight(self.bounds));
            [button setTitle:index ? @"More" : @"Less" forState:UIControlStateNormal];
            button.isAccessibilityElement = NO;
            button.accessibilityIdentifier = index ? @"more-canary" : @"less-canary";
            button.accessibilityLabel = @"row-label-canary";
            button.accessibilityValue = @"row-value-canary";
            [button addTarget:self action:index ? @selector(accessibilityIncrement)
                                                : @selector(accessibilityDecrement)
             forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:button];
        }
    }
    return self;
}

- (void)updateCount:(NSInteger)count {
    _count = count;
    self.accessibilityValue = [NSString stringWithFormat:@"%ld", (long)count];
    _readout.text = [NSString stringWithFormat:@"Count %ld", (long)count];
}

- (void)accessibilityIncrement { [self updateCount:_count + 1]; }
- (void)accessibilityDecrement { [self updateCount:_count - 1]; }
@end

// Report a very large, sparse accessibility container with constant storage.
// NSIntegerMax is also NSNotFound, so use an unambiguous finite count.
static const NSInteger virtualCount = 1 << 20;

@interface VirtualList : UIView
@property(nonatomic, readonly) BOOL reachedTail;
@end
@implementation VirtualList {
    UIAccessibilityElement *_first;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.accessibilityIdentifier = @"virtual-list";
        self.isAccessibilityElement = NO;
        _first = [[UIAccessibilityElement alloc] initWithAccessibilityContainer:self];
        _first.accessibilityIdentifier = @"virtual-item";
        _first.accessibilityLabel = @"First row";
        _first.accessibilityFrameInContainerSpace = self.bounds;
    }
    return self;
}

- (NSArray *)accessibilityElements { return nil; }
- (NSInteger)accessibilityElementCount { return virtualCount; }
- (id)accessibilityElementAtIndex:(NSInteger)index {
    if (index == virtualCount - 1) _reachedTail = YES;
    return index == 0 ? _first : nil;
}
- (NSInteger)indexOfAccessibilityElement:(id)element {
    return element == _first ? 0 : NSNotFound;
}
@end

@interface AccessibilityScreen : UIViewController
@end
@implementation AccessibilityScreen {
    UIView *_group;
    VirtualList *_list;
}

- (UILabel *)label:(NSString *)name frame:(CGRect)frame {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.accessibilityIdentifier = name;
    label.text = name;
    label.isAccessibilityElement = YES;
    return label;
}

- (UIButton *)button:(NSString *)name title:(NSString *)title frame:(CGRect)frame action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = frame;
    button.accessibilityIdentifier = name;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    // Nested offsets distinguish a local frame from window coordinates.
    UIView *wrapper = [[UIView alloc] initWithFrame:CGRectMake(12, 74, 344, 266)];
    wrapper.isAccessibilityElement = NO;
    wrapper.accessibilityLabel = @"anonymous-label-canary";
    [self.view addSubview:wrapper];
    _group = [[UIView alloc] initWithFrame:CGRectMake(12, 16, 320, 190)];
    _group.isAccessibilityElement = NO;
    _group.accessibilityIdentifier = @"group";
    _group.accessibilityLabel = @"group-label-canary";
    _group.accessibilityValue = @"group-value-canary";
    _group.backgroundColor = UIColor.secondarySystemBackgroundColor;
    [wrapper addSubview:_group];
    [_group addSubview:[self label:@"heading" frame:CGRectMake(20, 14, 280, 28)]];
    PrivateField *secret = [[PrivateField alloc] initWithFrame:CGRectMake(20, 52, 280, 44)];
    secret.accessibilityIdentifier = @"secret";
    secret.accessibilityLabel = @"Password";
    secret.secureTextEntry = YES;
    secret.text = @"secure-text-canary";
    secret.borderStyle = UITextBorderStyleRoundedRect;
    [_group addSubview:secret];
    [_group addSubview:[self button:@"rename" title:@"Rename group"
                             frame:CGRectMake(20, 126, 280, 44) action:@selector(rename)]];
    [wrapper addSubview:[self label:@"anonymous-child" frame:CGRectMake(32, 220, 280, 32)]];
    [self.view addSubview:[self button:@"budget" title:@"Toggle virtual list"
                                 frame:CGRectMake(44, 354, 280, 44) action:@selector(toggleList:)]];

    for (NSString *name in @[@"hidden", @"excluded", @"transparent"]) {
        UIView *group = [[UIView alloc] initWithFrame:CGRectMake(24, 420, 320, 44)];
        group.isAccessibilityElement = NO;
        group.accessibilityIdentifier = name;
        group.hidden = [name isEqual:@"hidden"];
        group.accessibilityElementsHidden = [name isEqual:@"excluded"];
        group.alpha = [name isEqual:@"transparent"] ? 0 : 1;
        [group addSubview:[self label:[name stringByAppendingString:@"-child"] frame:group.bounds]];
        [self.view addSubview:group];
    }

    UILabel *readout = [self label:@"row-count" frame:CGRectMake(248, 528, 96, 48)];
    [self.view addSubview:readout];
    [self.view addSubview:[[AdjustableRow alloc] initWithFrame:CGRectMake(24, 528, 208, 48)
                                                       readout:readout]];

    // Tap the blank strip to expose two distinct proxies with the same
    // receiver and bounds. Neither proxy is higher in UIKit's view stack.
    UIControl *pair = [[UIControl alloc] initWithFrame:CGRectMake(24, 616, 320, 56)];
    pair.isAccessibilityElement = NO;
    pair.accessibilityIdentifier = @"proxy-pair";
    pair.accessibilityElementsHidden = YES;
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *name in @[@"proxy-first", @"proxy-second"]) {
        UIAccessibilityElement *item = [[UIAccessibilityElement alloc] initWithAccessibilityContainer:pair];
        item.accessibilityIdentifier = name;
        item.accessibilityLabel = name;
        item.accessibilityTraits = UIAccessibilityTraitButton;
        item.accessibilityFrameInContainerSpace = pair.bounds;
        [items addObject:item];
    }
    pair.accessibilityElements = items;
    [pair addTarget:self action:@selector(toggleProxies:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:pair];
}

- (void)toggleProxies:(UIControl *)pair {
    pair.accessibilityElementsHidden = !pair.accessibilityElementsHidden;
    pair.backgroundColor = pair.accessibilityElementsHidden ? UIColor.clearColor : UIColor.tertiarySystemFillColor;
}

- (void)rename {
    _group.accessibilityIdentifier = @"group-renamed";
}

- (void)toggleList:(UIButton *)button {
    if (_list) {
        if (_list.reachedTail) button.accessibilityLabel = @"Traversal reached the final index";
        [_list removeFromSuperview];
        _list = nil;
    } else {
        _list = [[VirtualList alloc] initWithFrame:CGRectMake(24, 484, 320, 32)];
        [self.view addSubview:_list];
    }
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [AccessibilityScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface AccessibilityApp : UIResponder <UIApplicationDelegate>
@end
@implementation AccessibilityApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(AccessibilityApp.class));
    }
}
