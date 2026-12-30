// SwiftUI text entry and confirmation items on the phone profiles.
#import "phone_fidelity.h"
#import "phone_font_metrics.h"
#import "presentation_method.h"

// The undecorated body field fits to 65 pixels on the measured 3x
// host and to the next whole point on the phone. Match both the font
// and the measured size. Leave custom fields and other scales alone.
enum { DesktopFieldPixels = 65 };

static BOOL plainField(UITextField *field, Class type) {
    UIFont *font = field.font;
    return [field isMemberOfClass:type] && standardPhoneText(field.traitCollection) &&
           field.borderStyle == UITextBorderStyleNone && !field.secureTextEntry &&
           !field.background && !field.leftView && !field.rightView && !field.disabledBackground &&
           font.pointSize == 17 && desktopSystemMetrics(font) &&
           [font.fontName isEqualToString:@".SFNS-Regular"];
}

static CGSize fieldSize(UITextField *field, Class type, CGSize measured) {
    CGFloat scale = field.traitCollection.displayScale;
    if (fabs(measured.height * scale - DesktopFieldPixels) < .0001 && plainField(field, type))
        measured.height = ceil(measured.height);
    return measured;
}

// UIKit centers the placeholder separately. Match the baseline of a
// populated field in both display and editing, without moving a rect
// that already includes an inset or an earlier correction.
static void installFieldRect(Class type, SEL selector) {
    Method method = presentationMethod(type, selector, "FF");
    CGRect (*original)(id, SEL, CGRect) = (void *)method_getImplementation(method);
    presentationHook(type, selector, "FF", ^CGRect(UITextField *field, CGRect bounds) {
        CGRect rect = original(field, selector, bounds);
        if (!CGRectEqualToRect(rect, bounds) || !plainField(field, type) || !field.hasText) return rect;
        CGFloat scale = field.traitCollection.displayScale;
        if (bounds.size.height == ceil(DesktopFieldPixels / scale))
            rect.origin.y += phoneBaselineDelta(field.font, scale) / scale;
        return rect;
    });
}

static void installTextFields(void) {
    Class type = NSClassFromString(@"SwiftUI.UIKitTextField");
    if (![type isSubclassOfClass:UITextField.class]) return;
    SEL fit = @selector(sizeThatFits:);
    SEL intrinsic = @selector(intrinsicContentSize);
    SEL display = @selector(textRectForBounds:);
    SEL editing = @selector(editingRectForBounds:);
    Method measure = presentationMethod(type, fit, "ZZ");
    Method natural = presentationMethod(type, intrinsic, "Z");
    if (!measure || !natural || !presentationMethod(type, display, "FF") ||
        !presentationMethod(type, editing, "FF")) return;
    CGSize (*size)(id, SEL, CGSize) = (void *)method_getImplementation(measure);
    CGSize (*ideal)(id, SEL) = (void *)method_getImplementation(natural);
    presentationHook(type, fit, "ZZ", ^CGSize(UITextField *field, CGSize proposal) {
        return fieldSize(field, type, size(field, fit, proposal));
    });
    presentationHook(type, intrinsic, "Z", ^CGSize(UITextField *field) {
        return fieldSize(field, type, ideal(field, intrinsic));
    });
    installFieldRect(type, display);
    installFieldRect(type, editing);
}

// SwiftUI gives implicit confirmation titles both a filled background
// and white attributed text on the host. Explicit prominent styles carry
// a tint, even when they use the default accent. Keep their attributes.
API_AVAILABLE(ios(26.0))
static BOOL automaticTitle(UIBarButtonItem *item, Class type, NSDictionary *attributes) {
    if (![item isMemberOfClass:type] || item.style != UIBarButtonItemStyleProminent ||
        item.tintColor || item.target != item || item.action != NSSelectorFromString(@"performAction:") ||
        item.primaryAction || item.customView || item.menu || item.hidesSharedBackground ||
        !item.title.length || item.image) return NO;
    UIFont *font = attributes[NSFontAttributeName];
    UIColor *color = attributes[NSForegroundColorAttributeName];
    if (![font isKindOfClass:UIFont.class] || ![color isKindOfClass:UIColor.class] ||
        font.pointSize != 17 || !desktopSystemMetrics(font) ||
        ![font.fontName isEqualToString:@".SFNS-Semibold"]) return NO;
    CGFloat red, green, blue, alpha;
    return [color getRed:&red green:&green blue:&blue alpha:&alpha] &&
           red == 1 && green == 1 && blue == 1 && alpha == 1;
}

static void installBarItemStyle(void) {
    if (@available(iOS 26.0, *)) {
        Class type = NSClassFromString(@"SwiftUI.UIKitBarButtonItem");
        if (![type isSubclassOfClass:UIBarButtonItem.class]) return;
        SEL fill = NSSelectorFromString(@"_prefersFilledAppearance");
        SEL attrs = @selector(titleTextAttributesForState:);
        Method filled = presentationMethod(type, fill, "B");
        Method method = presentationMethod(type, attrs, "@Q");
        if (!method || !filled) return;
        BOOL (*read)(id, SEL) = (void *)method_getImplementation(filled);
        NSDictionary *(*attributes)(id, SEL, UIControlState) = (void *)method_getImplementation(method);
        presentationHook(type, fill, "B", ^BOOL(UIBarButtonItem *item) {
            if (!read(item, fill)) return NO;
            return !automaticTitle(item, type, attributes(item, attrs, UIControlStateNormal));
        });
        presentationHook(type, attrs, "@Q", ^NSDictionary *(UIBarButtonItem *item, UIControlState state) {
            NSDictionary *result = attributes(item, attrs, state);
            if (state != UIControlStateNormal || !automaticTitle(item, type, result)) return result;
            NSMutableDictionary *copy = [result mutableCopy];
            copy[NSForegroundColorAttributeName] = UIColor.labelColor;
            return [copy copy];
        });
    }
}

void appsim_phone_install_actions(void) {
    installTextFields();
    installBarItemStyle();
}
