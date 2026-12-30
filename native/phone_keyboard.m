#import "phone_keyboard.h"
#import "phone_key.h"
#import "key_hold.h"
#import "text_selection.h"
#include <stdlib.h>
#include <string.h>

extern double phW, phH;
extern BOOL phLand;

// Use the same tracking guide as the show and hide path. A rotation changes
// its width even with no keyboard. UIKit supplies the hidden safe-area inset.
static void resizeTrackingGuide(UIWindow *window, CGSize size) {
    SEL getGuide = NSSelectorFromString(@"_primaryKeyboardTrackingGuide");
    SEL resize = NSSelectorFromString(@"changeSizingConstants:");
    if (![window respondsToSelector:getGuide]) return;
    NSMethodSignature *getter = [window methodSignatureForSelector:getGuide];
    if (getter.numberOfArguments != 2 || getter.methodReturnType[0] != '@') return;
    id guide = ((id (*)(id, SEL))[window methodForSelector:getGuide])(window, getGuide);
    if (![guide respondsToSelector:resize]) return;
    NSMethodSignature *signature = [guide methodSignatureForSelector:resize];
    if (signature.numberOfArguments != 3 || strcmp(signature.methodReturnType, @encode(BOOL)) ||
        strcmp([signature getArgumentTypeAtIndex:2], @encode(CGSize))) return;
    ((BOOL (*)(id, SEL, CGSize))[guide methodForSelector:resize])(guide, resize, size);
    [window setNeedsLayout];
}

static UIColor *keyColor(unsigned light, unsigned dark) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        unsigned rgb = traits.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
        return [UIColor colorWithRed:(rgb >> 16) / 255.0 green:((rgb >> 8) & 255) / 255.0
                                blue:(rgb & 255) / 255.0 alpha:1];
    }];
}

typedef NS_ENUM(NSInteger, KeyboardPage) { Letters, Numbers, Symbols, Keypad };

// Inspect only a short run before the insertion point. A delegate may have
// reformatted the text or moved the caret. Never read a secure field's text.
static BOOL automaticShift(UIResponder<UIKeyInput, UITextInputTraits> *field) {
    UITextAutocapitalizationType mode = field.autocapitalizationType;
    if (mode == UITextAutocapitalizationTypeAllCharacters) return YES;
    if (field.isSecureTextEntry || mode == UITextAutocapitalizationTypeNone ||
        field.keyboardType == UIKeyboardTypeEmailAddress || field.keyboardType == UIKeyboardTypeURL) return NO;
    if (!field.hasText) return YES;
    if (![field conformsToProtocol:@protocol(UITextInput)]) return NO;
    id<UITextInput> input = (id)field;
    if (input.markedTextRange) return NO;
    UITextPosition *caret = input.selectedTextRange.start;
    if (!caret) return NO;
    UITextPosition *beginning = input.beginningOfDocument;
    NSInteger offset = [input offsetFromPosition:beginning toPosition:caret];
    if (offset == 0) return YES;
    if (offset < 0 || offset == NSNotFound) return NO;
    NSInteger count = MIN(offset, 32);
    UITextPosition *before = offset == count ? beginning : [input positionFromPosition:caret offset:-count];
    UITextRange *range = before ? [input textRangeFromPosition:before toPosition:caret] : nil;
    NSString *context = range ? [input textInRange:range] : nil;
    if (!context.length || context.length > 32) return NO;
    NSUInteger end = context.length;
    if (mode == UITextAutocapitalizationTypeWords) {
        return [NSCharacterSet.whitespaceAndNewlineCharacterSet
                characterIsMember:[context characterAtIndex:end - 1]];
    }
    // Sentence mode needs a separator after punctuation. A period in a
    // decimal number, address or URL must leave the next letter lowercase.
    while (end) {
        unichar c = [context characterAtIndex:end - 1];
        if ([NSCharacterSet.newlineCharacterSet characterIsMember:c]) return YES;
        if (![NSCharacterSet.whitespaceCharacterSet characterIsMember:c]) break;
        end--;
    }
    if (!end) return offset == count;
    if (end == context.length) return NO;
    NSCharacterSet *closers = [NSCharacterSet characterSetWithCharactersInString:@"\"'”’»)]}"];
    while (end && [closers characterIsMember:[context characterAtIndex:end - 1]]) end--;
    return end && [[NSCharacterSet characterSetWithCharactersInString:@".!?…。！？"]
                   characterIsMember:[context characterAtIndex:end - 1]];
}

static BOOL canReturn(id<UIKeyInput> field) {
    // Some custom UIKeyInput implementations supply only a subset of traits.
    return ![field respondsToSelector:@selector(enablesReturnKeyAutomatically)] ||
           ![(id<UITextInputTraits>)field enablesReturnKeyAutomatically] || field.hasText;
}

@interface AppsimPhoneKeyboard : UIView
- (void)configure:(UIResponder<UIKeyInput, UITextInputTraits> *)field;
- (void)didEdit:(id<UIKeyInput>)field;
- (void)updateGeometry;
@end

@implementation AppsimPhoneKeyboard {
    __weak UIResponder<UIKeyInput, UITextInputTraits> *_field;
    KeyboardPage _page;
    BOOL _shift, _capsLock, _returnEnabled;
    NSTimeInterval _lastShift;
    BOOL _portuguese;
    NSString *_decimalSeparator;
    NSArray<NSArray<AppsimPhoneKey *> *> *_rows;
    AppsimPhoneKey *_dismiss;
    AppsimKeyHold *_hold;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        // Follow the launch profile, independent of the Mac's preferred locale.
        const char *language = getenv("APPSIM_LANGUAGE");
        _portuguese = language && strcmp(language, "pt-BR") == 0;
        _decimalSeparator = _portuguese ? @"," : @".";
        self.accessibilityIdentifier = @"appsim.keyboard";
        self.isAccessibilityElement = NO;
        self.backgroundColor = keyColor(0xd6dae1, 0x252528);
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.cornerRadius = 16;
        self.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    }
    return self;
}

- (void)updateGeometry {
    UIWindow *window = self.window;
    UIView *host = appsim_keyboard_overlay(window);
    if (!host || self.superview != host) return;
    CGRect begin = host.frame;
    CGRect end = keyboard_frame();
    if (CGRectIsEmpty(end) || CGRectEqualToRect(begin, end)) return;
    // Rotation or a new input accessory can resize the same visible panel.
    NSDictionary *info = @{
        UIKeyboardFrameBeginUserInfoKey: [NSValue valueWithCGRect:begin],
        UIKeyboardFrameEndUserInfoKey: [NSValue valueWithCGRect:end],
        UIKeyboardAnimationDurationUserInfoKey: @0,
        UIKeyboardAnimationCurveUserInfoKey: @(UIViewAnimationCurveEaseInOut),
        UIKeyboardIsLocalUserInfoKey: @YES
    };
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    UIScreen *screen = window.windowScene.screen;
    NSNotification *change = [NSNotification notificationWithName:UIKeyboardWillChangeFrameNotification
                                                         object:screen userInfo:info];
    appsim_keyboard_post_frame(change);
    if (host != appsim_keyboard_overlay(window) || !CGRectEqualToRect(end, keyboard_frame())) return;
    host.frame = end;
    resizeTrackingGuide(window, end.size);
    appsim_keyboard_notify_layout(window, change);
    [window layoutIfNeeded];
    [center postNotificationName:UIKeyboardDidChangeFrameNotification object:screen userInfo:info];
}

- (void)configure:(UIResponder<UIKeyInput, UITextInputTraits> *)field {
    if (_field != field) appsim_forget_selection();
    [_hold cancel];
    _hold = [[AppsimKeyHold alloc] initWithField:field];
    _lastShift = 0;
    _capsLock = NO;
    _field = field;
    _returnEnabled = canReturn(field);
    switch (field.keyboardType) {
        case UIKeyboardTypeNumberPad:
        case UIKeyboardTypeASCIICapableNumberPad:
        case UIKeyboardTypeDecimalPad:
        case UIKeyboardTypePhonePad:
            _page = Keypad;
            break;
        case UIKeyboardTypeNumbersAndPunctuation:
            _page = Numbers;
            break;
        default:
            _page = Letters;
    }
    _shift = automaticShift(field);
    self.overrideUserInterfaceStyle = field.keyboardAppearance == UIKeyboardAppearanceDark
        ? UIUserInterfaceStyleDark : field.keyboardAppearance == UIKeyboardAppearanceLight
        ? UIUserInterfaceStyleLight : UIUserInterfaceStyleUnspecified;
    [self rebuild];
}

- (void)didEdit:(id<UIKeyInput>)field {
    // Keep the held key mounted until the last event. Recompute shift
    // once after release, including after erasing a word boundary.
    if (_field != field || !_field.isFirstResponder || !self.window || _hold.active) return;
    _lastShift = 0;
    BOOL shift = _capsLock || automaticShift(_field);
    BOOL enabled = canReturn(_field);
    BOOL changed = (_page == Letters && _shift != shift) ||
                   (_page != Keypad && _returnEnabled != enabled);
    _shift = shift;
    _returnEnabled = enabled;
    if (changed) [self rebuild];
}

- (NSString *)returnTitle {
    switch (_field.returnKeyType) {
        case UIReturnKeyGo: return _portuguese ? @"ir" : @"go";
        case UIReturnKeyNext: return _portuguese ? @"seguinte" : @"next";
        case UIReturnKeySearch: return _portuguese ? @"buscar" : @"search";
        case UIReturnKeySend: return _portuguese ? @"enviar" : @"send";
        case UIReturnKeyJoin: return _portuguese ? @"entrar" : @"join";
        case UIReturnKeyRoute: return _portuguese ? @"rota" : @"route";
        case UIReturnKeyDone: return _portuguese ? @"concluído" : @"done";
        case UIReturnKeyContinue: return _portuguese ? @"continuar" : @"continue";
        case UIReturnKeyEmergencyCall: return _portuguese ? @"ligar" : @"call";
        default: return _portuguese ? @"retorno" : @"return";
    }
}

- (AppsimPhoneKey *)key:(NSString *)token weight:(CGFloat)weight {
    AppsimPhoneKey *key = [AppsimPhoneKey new];
    key.token = token;
    key.weight = weight;
    NSString *identifier = [token isEqual:@"@"] ? @"at" : [token isEqual:@"."] ? @"period" : token;
    if (_page == Keypad && _field.keyboardType == UIKeyboardTypeDecimalPad &&
        [token isEqual:_decimalSeparator]) identifier = @"decimal";
    key.accessibilityIdentifier = [@"appsim.keyboard." stringByAppendingString:identifier];
    key.isAccessibilityElement = YES;
    key.accessibilityTraits = UIAccessibilityTraitButton | UIAccessibilityTraitKeyboardKey;
    BOOL character = token.length == 1;
    NSString *title = character && _shift && _page == Letters ? token.uppercaseString : token;
    NSString *symbol = nil;
    if ([token isEqual:@"shift"]) {
        symbol = _capsLock ? @"capslock.fill" : _shift ? @"shift.fill" : @"shift";
        if (_capsLock) key.accessibilityValue = @"locked";
    }
    if ([token isEqual:@"delete"]) symbol = @"delete.left";
    if ([token isEqual:@"dismiss"]) symbol = @"keyboard.chevron.compact.down";
    if ([token isEqual:@"numbers"]) title = @"123";
    if ([token isEqual:@"letters"]) title = @"ABC";
    if ([token isEqual:@"symbols"]) title = @"#+=";
    if ([token isEqual:@"return"]) title = self.returnTitle;
    if (_portuguese) {
        if ([token isEqual:@"shift"]) title = @"maiúsculas";
        if ([token isEqual:@"space"]) title = @"espaço";
        if ([token isEqual:@"delete"]) title = @"apagar";
        if ([token isEqual:@"dismiss"]) title = @"ocultar teclado";
    }
    key.accessibilityLabel = title;
    if (_page == Letters && character && !_field.isSecureTextEntry &&
        [[NSCharacterSet lowercaseLetterCharacterSet] characterIsMember:[token characterAtIndex:0]])
        [key enableCharacterPreviewForField:_field];
    BOOL dialSymbols = _page == Keypad && [token isEqual:@"+"];
    if (dialSymbols || (_page == Letters && character && _field.keyboardType != UIKeyboardTypeASCIICapable))
        [key enableAlternatesForUppercase:_shift secure:_field.isSecureTextEntry];
    BOOL active = [token isEqual:@"shift"] && _shift;
    BOOL enter = [token isEqual:@"return"];
    if (enter && !_returnEnabled) {
        key.enabled = NO;
        key.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    }
    BOOL action = enter && _returnEnabled && _field.returnKeyType != UIReturnKeyDefault;
    BOOL ordinary = character || [token isEqual:@"space"];
    if (active) key.accessibilityTraits |= UIAccessibilityTraitSelected;
    UIColor *ink = !key.enabled ? UIColor.secondaryLabelColor
        : action ? UIColor.whiteColor : active ? UIColor.blackColor : UIColor.labelColor;
    BOOL unfilled = _page == Keypad && (dialSymbols || [token isEqual:@"delete"]);
    if (!unfilled && ![token isEqual:@"dismiss"]) {
        key.backgroundColor = action ? UIColor.systemBlueColor : active ? UIColor.whiteColor
            : ordinary ? keyColor(0xffffff, 0x5c5c60) : keyColor(0xadb5c1, 0x3a3a3e);
        key.layer.cornerCurve = kCACornerCurveContinuous;
        key.layer.cornerRadius = 8;
        key.layer.shadowOpacity = .28;
        key.layer.shadowRadius = .35;
        key.layer.shadowOffset = CGSizeMake(0, 1);
    }
    UIImage *image = symbol ? [UIImage systemImageNamed:symbol] : nil;
    UIView *content;
    if (image) {
        UIImageView *icon = [[UIImageView alloc] initWithImage:image];
        icon.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:20];
        icon.tintColor = ink;
        icon.contentMode = UIViewContentModeCenter;
        content = icon;
    } else {
        UILabel *label = [UILabel new];
        label.text = dialSymbols ? @"+ ∗ #" : title;
        CGFloat cap = _page == Keypad ? (dialSymbols ? 21 : 28) : _shift ? 22 : 24;
        label.font = [UIFont systemFontOfSize:character ? cap : 16];
        label.textColor = ink;
        label.textAlignment = NSTextAlignmentCenter;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = .65;
        content = label;
    }
    content.userInteractionEnabled = NO;
    [key addSubview:content];
    if (_page == Keypad && character) [key addDialLetters];
    [key addTarget:self action:@selector(press:) forControlEvents:UIControlEventTouchUpInside];
    [_hold attach:key];
    [self addSubview:key];
    return key;
}

- (NSArray<AppsimPhoneKey *> *)row:(NSString *)characters withSides:(NSString *)left {
    NSMutableArray *row = [NSMutableArray array];
    CGFloat side = (10 - (CGFloat)characters.length) / 2;
    if (left) [row addObject:[self key:left weight:side]];
    for (NSUInteger i = 0; i < characters.length; ++i) {
        [row addObject:[self key:[characters substringWithRange:NSMakeRange(i, 1)] weight:1]];
    }
    if (left) [row addObject:[self key:@"delete" weight:side]];
    return row;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) [_hold cancel];
}

- (void)rebuild {
    [_hold cancel];
    for (UIView *key in self.subviews) [key removeFromSuperview];
    if (_page == Keypad) {
        NSMutableArray *bottom = [NSMutableArray array];
        if (_field.keyboardType == UIKeyboardTypeDecimalPad)
            [bottom addObject:[self key:_decimalSeparator weight:1]];
        else if (_field.keyboardType == UIKeyboardTypePhonePad)
            [bottom addObject:[self key:@"+" weight:1]];
        [bottom addObject:[self key:@"0" weight:1]];
        [bottom addObject:[self key:@"delete" weight:1]];
        _rows = @[[self row:@"123" withSides:nil], [self row:@"456" withSides:nil],
                  [self row:@"789" withSides:nil], bottom];
    } else {
        NSMutableArray *bottom = [NSMutableArray array];
        [bottom addObject:[self key:_page == Letters ? @"numbers" : @"letters" weight:1.5]];
        BOOL email = _page == Letters && _field.keyboardType == UIKeyboardTypeEmailAddress;
        BOOL url = _page == Letters && _field.keyboardType == UIKeyboardTypeURL;
        [bottom addObject:[self key:@"space" weight:email || url ? 4 : 6]];
        if (email || url) {
            [bottom addObject:[self key:email ? @"@" : @"/" weight:1]];
            [bottom addObject:[self key:@"." weight:1]];
        }
        [bottom addObject:[self key:@"return" weight:2.5]];
        NSString *first = _page == Letters ? @"qwertyuiop" : _page == Numbers ? @"1234567890" : @"[]{}#%^*+=";
        NSString *second = _page == Letters ? @"asdfghjkl" : _page == Numbers ? @"-/:;()$&@\"" : @"_\\|~<>€£¥•";
        NSString *left = _page == Letters ? @"shift" : _page == Numbers ? @"symbols" : @"numbers";
        _rows = @[[self row:first withSides:nil], [self row:second withSides:nil],
                  [self row:_page == Letters ? @"zxcvbnm" : @".,?!'" withSides:left], bottom];
    }
    _dismiss = [self key:@"dismiss" weight:1];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds), height = CGRectGetHeight(self.bounds);
    if (width <= 0 || height <= 0) return;
    BOOL wide = width > height * 2;
    // Keep the whole dismiss target above the home gesture inset. In
    // landscape the side gutters have room for a thumb-sized key without
    // shortening four rows or placing a control across the home edge.
    CGFloat edge = MAX(62, MAX(self.safeAreaInsets.left, self.safeAreaInsets.right));
    CGFloat margin = wide ? edge + 56 : 2;
    CGFloat top = wide ? 4 : 16, bottom = wide ? 24 : 86;
    CGFloat unit = (width - margin * 2) / (_page == Keypad ? 3 : 10);
    CGFloat pitch = (height - top - bottom) / 4;
    CGFloat y = top;
    for (NSArray<AppsimPhoneKey *> *row in _rows) {
        CGFloat units = 0;
        for (AppsimPhoneKey *key in row) units += key.weight;
        // The number pad leaves the lower left cell empty. Submission,
        // when present, belongs to the app's input accessory.
        CGFloat x = (_page == Keypad && units == 2) ? margin + unit : (width - units * unit) / 2;
        for (AppsimPhoneKey *key in row) {
            CGFloat next = x + key.weight * unit;
            CGFloat gap = wide ? 3 : 5;
            key.frame = CGRectMake(round(x) + 3, round(y) + gap, round(next) - round(x) - 6,
                                   round(y + pitch) - round(y) - gap * 2);
            x = next;
        }
        y += pitch;
    }
    _dismiss.frame = wide ? CGRectMake(width - edge - 50, y - 44, 44, 44)
                          : CGRectMake(width - margin - 60, y, 52, 52);
}

- (void)press:(AppsimPhoneKey *)key {
    UIResponder<UIKeyInput, UITextInputTraits> *field = _field;
    // A delegate may switch responders synchronously during insertion. Never
    // deliver a key from a previous layout to the newly focused field.
    if (!field.isFirstResponder || key.superview != self || !self.window ||
        [(UIView *)field window] != self.window) return;
    AppsimEditGuard current = ^BOOL{
        return self->_field == field && field.isFirstResponder && self.window &&
            [(UIView *)field window] == self.window;
    };
    NSString *token = key.alternate ?: key.token;
    if (![token isEqual:@"shift"]) _lastShift = 0;
    if ([token isEqual:@"dismiss"]) {
        [field resignFirstResponder];
    } else if ([token isEqual:@"delete"]) {
        appsim_edit_key(field, @"delete_backward", current);
    } else if ([token isEqual:@"return"]) {
        appsim_edit_key(field, @"return", current);
    } else if ([token isEqual:@"shift"] || [token isEqual:@"numbers"] ||
               [token isEqual:@"letters"] || [token isEqual:@"symbols"]) {
        if ([token isEqual:@"shift"]) {
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (_capsLock) {
                _capsLock = _shift = NO;
                _lastShift = 0;
            } else if (_lastShift && now - _lastShift <= .35) {
                _capsLock = _shift = YES;
                _lastShift = 0;
            } else {
                _shift = !_shift;
                _lastShift = now;
            }
        } else {
            _page = [token isEqual:@"numbers"] ? Numbers : [token isEqual:@"letters"] ? Letters : Symbols;
        }
        [self rebuild];
    } else {
        NSString *value = [token isEqual:@"space"] ? @" " : token;
        appsim_keyboard_commit(field, _shift && _page == Letters ? value.uppercaseString : value, current);
        [self didEdit:field];
    }
}
@end

static AppsimPhoneKeyboard *panel;

void appsim_keyboard_did_edit(id<UIKeyInput> field) {
    [panel didEdit:field];
}

static BOOL selectionKey(NSString *key) {
    return [key isEqual:@"move_left"] || [key isEqual:@"move_right"] ||
           [key isEqual:@"select_left"] || [key isEqual:@"select_right"];
}

static BOOL clipboardKey(NSString *key) {
    return [key isEqual:@"copy"] || [key isEqual:@"cut"] || [key isEqual:@"paste"];
}

BOOL appsim_key_valid(NSString *key) {
    return [key isKindOfClass:NSString.class] &&
           ([key isEqual:@"select_all"] || [key isEqual:@"delete_backward"] ||
            [key isEqual:@"return"] || selectionKey(key) || clipboardKey(key));
}

NSString *appsim_edit_key(id<UIKeyInput> field, NSString *key, AppsimEditGuard current) {
    if (selectionKey(key)) {
        NSString *error = appsim_move_selection(field, key, current);
        if (!error) appsim_keyboard_did_edit(field);
        return error;
    }
    if (clipboardKey(key)) {
        NSString *error = appsim_clipboard_key(field, key, current);
        if (!error && ![key isEqual:@"copy"]) appsim_keyboard_did_edit(field);
        return error;
    }
    appsim_forget_selection();
    if ([key isEqual:@"select_all"]) {
        if (![field conformsToProtocol:@protocol(UITextInput)]) return @"unsupported";
        id<UITextInput> input = (id)field;
        UITextRange *all = [input textRangeFromPosition:input.beginningOfDocument
                                            toPosition:input.endOfDocument];
        if (!all) return @"unsupported";
        input.selectedTextRange = all;
    } else if ([key isEqual:@"delete_backward"]) {
        NSString *error = appsim_keyboard_commit(field, @"", current);
        if (error) return error;
    } else if ([key isEqual:@"return"]) {
        // A keyboard command and a tap must respect the same editor policy.
        if (!canReturn(field)) return nil;
        if ([field isKindOfClass:UITextField.class]) {
            UITextField *text = (UITextField *)field;
            id<UITextFieldDelegate> delegate = text.delegate;
            if ([delegate respondsToSelector:@selector(textFieldShouldReturn:)] &&
                ![delegate textFieldShouldReturn:text]) return nil;
            if (!current()) return @"input_failed";
            [text sendActionsForControlEvents:UIControlEventEditingDidEndOnExit];
            if (text.isFirstResponder && text.returnKeyType == UIReturnKeyDone) [text resignFirstResponder];
        } else {
            NSString *error = appsim_keyboard_commit(field, @"\n", current);
            if (error) return error;
        }
    } else {
        return @"invalid_request";
    }
    appsim_keyboard_did_edit(field);
    return nil;
}

BOOL appsim_keyboard_sync_window(UIWindow *window) {
    if (window.hidden || window.windowLevel != UIWindowLevelNormal || !window.rootViewController ||
        (panel.window && panel.window != window) ||
        ![window.windowScene.session.role isEqual:UIWindowSceneSessionRoleApplication]) return YES;
    CGSize target = phLand ? CGSizeMake(phH, phW) : CGSizeMake(phW, phH);
    if (!CGSizeEqualToSize(window.bounds.size, target)) return NO;
    [window layoutIfNeeded];
    if (panel.window == window) [panel updateGeometry];
    else if (CGRectIsEmpty(keyboard_frame())) resizeTrackingGuide(window, CGSizeMake(target.width, 0));
    return YES;
}

// An orientation notification can precede the window resize. Deliver the
// new keyboard rectangle only after the window uses its coordinate system.
// Coalesce notifications, including a second turn before the first finishes.
static void scheduleGeometry(unsigned remaining) {
    static BOOL scheduled;
    if (!NSThread.isMainThread || scheduled || !remaining) return;
    scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 60), dispatch_get_main_queue(), ^{
        scheduled = NO;
        BOOL waiting = NO;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (!appsim_keyboard_sync_window(window)) waiting = YES;
            }
        }
        if (waiting) scheduleGeometry(remaining - 1);
    });
}

__attribute__((constructor)) static void observeKeyboardGeometry(void) {
    if (!getenv("APPSIM_PHONE") || !getenv("APPSIM_SOCK")) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIWindowDidBecomeVisibleNotification, UIWindowDidBecomeKeyNotification,
                                      UISceneDidActivateNotification, UIDeviceOrientationDidChangeNotification]) {
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            scheduleGeometry(60);
        }];
    }
}

UIView *appsim_keyboard(UIResponder *field) {
    NSCAssert(NSThread.isMainThread, @"Keyboard UI must run on the main thread");
    if (!panel) panel = [[AppsimPhoneKeyboard alloc] initWithFrame:keyboard_frame()];
    [panel configure:(id)field];
    return panel;
}
