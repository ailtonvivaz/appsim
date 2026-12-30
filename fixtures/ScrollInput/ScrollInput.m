#import <UIKit/UIKit.h>
#include <math.h>

static NSArray<NSNumber *> *rect(CGRect frame) {
    if (CGRectIsNull(frame) || CGRectIsInfinite(frame)) return @[];
    return @[@(frame.origin.x), @(frame.origin.y), @(frame.size.width), @(frame.size.height)];
}

static CGRect frameInWindow(UIView *view) {
    return [view convertRect:view.bounds toView:view.window];
}

@interface ScrollInputScreen : UIViewController
- (NSDictionary *)measurement;
@end

// Read actual UIKit state on demand, independently of the keyboard listener.
@interface ScrollReadout : UILabel
@property(nonatomic, weak) ScrollInputScreen *screen;
@end

@implementation ScrollReadout
- (NSString *)accessibilityValue {
    NSDictionary *report = [self.screen measurement];
    if (!report) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:NULL];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}
@end

@implementation ScrollInputScreen {
    UIScrollView *_scroll;
    UITextField *_first, *_second, *_later, *_editor;
    NSArray<UIButton *> *_buttons;
    ScrollReadout *_readout;
    NSString *_mode;
    NSDictionary *_lastChange;
    NSUInteger _changes, _writes;
    BOOL _prepared;
}

- (UITextField *)field:(NSString *)name title:(NSString *)title {
    UITextField *field = [UITextField new];
    field.accessibilityIdentifier = name;
    field.placeholder = title;
    field.font = [UIFont systemFontOfSize:16];
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.spellCheckingType = UITextSpellCheckingTypeNo;
    field.returnKeyType = UIReturnKeyDone;
    field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14, 44)];
    field.leftViewMode = UITextFieldViewModeAlways;
    field.textColor = UIColor.blackColor;
    field.backgroundColor = [UIColor colorWithRed:.78 green:.94 blue:.90 alpha:1];
    field.layer.cornerRadius = 10;
    [field addTarget:self action:@selector(began:) forControlEvents:UIControlEventEditingDidBegin];
    [_scroll addSubview:field];
    return field;
}

- (UIButton *)button:(NSString *)name title:(NSString *)title {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = name;
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:@selector(selectMode:) forControlEvents:UIControlEventTouchUpInside];
    [_scroll addSubview:button];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Scroll and input";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.edgesForExtendedLayout = UIRectEdgeAll;
    self.extendedLayoutIncludesOpaqueBars = YES;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    _scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    _scroll.alwaysBounceVertical = YES;
    [self.view addSubview:_scroll];
    _first = [self field:@"first" title:@"First field"];
    _second = [self field:@"second" title:@"Second field"];
    _later = [self field:@"later" title:@"Field after scrolling"];
    _editor = _first;
    _buttons = @[[self button:@"passive" title:@"No listener"],
                 [self button:@"rotation" title:@"Skip first clamp"],
                 [self button:@"never" title:@"No adjustment"],
                 [self button:@"advance" title:@"Scroll down"]];
    _mode = @"clamp";
    _readout = [ScrollReadout new];
    _readout.screen = self;
    _readout.accessibilityIdentifier = @"measurement";
    _readout.isAccessibilityElement = YES;
    _readout.textAlignment = NSTextAlignmentCenter;
    _readout.textColor = UIColor.secondaryLabelColor;
    _readout.text = @"Automatic insets";
    [_scroll addSubview:_readout];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardWillChange:)
        name:UIKeyboardWillChangeFrameNotification object:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // Keep content coordinates independent of orientation. No layout pass
    // restores the scroll offset or compensates for a covered editor.
    CGFloat width = _scroll.bounds.size.width;
    _scroll.contentSize = CGSizeMake(width, 1440);
    _first.frame = CGRectMake(16, 12, width - 32, 44);
    _second.frame = CGRectMake(16, 128, width - 32, 44);
    _later.frame = CGRectMake(16, 600, width - 32, 44);
    _readout.frame = CGRectMake(16, 68, width - 32, 44);
    CGFloat column = (width - 32) / 2;
    for (NSUInteger i = 0; i < _buttons.count; ++i) {
        _buttons[i].frame = CGRectMake(16 + column * (i % 2), 188 + 52 * (i / 2), column, 44);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_prepared) return;
    _prepared = YES;
    [_scroll setContentOffset:CGPointMake(0, -_scroll.adjustedContentInset.top) animated:NO];
}

- (void)began:(UITextField *)field {
    _editor = field;
}

- (void)selectMode:(UIButton *)button {
    // One setup choice per launch, always before editing.
    if (![_mode isEqual:@"clamp"] || _changes || _editor.isFirstResponder) return;
    _mode = button.accessibilityIdentifier;
    _readout.text = button.currentTitle;
    if ([_mode isEqual:@"passive"]) {
        [NSNotificationCenter.defaultCenter removeObserver:self
            name:UIKeyboardWillChangeFrameNotification object:nil];
    } else if ([_mode isEqual:@"never"]) {
        _editor = _second;
        _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        [_scroll setContentOffset:CGPointZero animated:NO];
    } else if ([_mode isEqual:@"advance"]) {
        _editor = _later;
        [_scroll setContentOffset:CGPointMake(0, CGRectGetMinY(_later.frame) - 132) animated:NO];
    }
}

- (void)keyboardWillChange:(NSNotification *)event {
    CGRect end = [event.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    UIEdgeInsets raw = _scroll.contentInset;
    CGFloat previousBottom = raw.bottom;
    raw.bottom = MAX(0, CGRectGetMaxY(frameInWindow(_scroll)) - CGRectGetMinY(end));
    if (fabs(raw.bottom - previousBottom) < .5) return;
    _changes++;
    CGFloat before = _scroll.contentOffset.y;
    CGFloat adjusted = _scroll.adjustedContentInset.top;
    CGFloat fieldY = CGRectGetMinY(frameInWindow(_editor));
    _scroll.contentInset = raw;

    // Deliberately reproduce a listener that bounds its scroll operation
    // using the explicit inset only. Record values immediately around the
    // write so a later layout cannot be mistaken for the original cause.
    CGFloat requested = MAX(before, -raw.top);
    CGFloat prewrite = _scroll.contentOffset.y;
    BOOL skip = [_mode isEqual:@"rotation"] && _changes == 1;
    if (!skip && fabs(requested - prewrite) > .5) {
        [_scroll setContentOffset:CGPointMake(_scroll.contentOffset.x, requested) animated:NO];
    }
    CGFloat after = _scroll.contentOffset.y;
    BOOL wrote = !skip && fabs(after - prewrite) > .5;
    if (wrote) _writes++;
    _lastChange = @{
        @"oldBottom": @(previousBottom), @"newBottom": @(raw.bottom),
        @"before": @(before), @"adjusted": @(adjusted), @"fieldY": @(fieldY),
        @"prewrite": @(prewrite), @"after": @(after), @"wrote": @(wrote),
        @"afterFieldY": @(CGRectGetMinY(frameInWindow(_editor)))
    };
}

- (NSDictionary *)measurement {
    if (!_scroll.window) return nil;
    NSArray *caret = @[];
    if (_editor.isFirstResponder && _editor.selectedTextRange) {
        CGRect local = [_editor caretRectForPosition:_editor.selectedTextRange.end];
        caret = rect([_editor convertRect:local toView:_editor.window]);
    }
    return @{
        @"prepared": @(_prepared), @"mode": _mode, @"focus": @(_editor.isFirstResponder),
        @"length": @(_editor.text.length), @"field": rect(frameInWindow(_editor)), @"caret": caret,
        @"bar": rect(frameInWindow(self.navigationController.navigationBar)),
        @"scroll": rect(frameInWindow(_scroll)), @"offset": @(_scroll.contentOffset.y),
        @"adjusted": @(_scroll.adjustedContentInset.top), @"top": @(_scroll.contentInset.top),
        @"bottom": @(_scroll.contentInset.bottom), @"changes": @(_changes), @"writes": @(_writes),
        @"event": _lastChange ?: @{}
    };
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [[UINavigationController alloc]
        initWithRootViewController:[ScrollInputScreen new]];
    [self.window makeKeyAndVisible];
}
@end

@interface ScrollInputApp : UIResponder <UIApplicationDelegate>
@end
@implementation ScrollInputApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ScrollInputApp.class));
    }
}
