#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// RGBA values in light, light elevated, dark and dark elevated order.
// Only named system colors in this table use the phone palette.
static const struct {
    const char *name;
    uint32_t rgba[4];
} phonePalette[] = {
    {"groupTableViewBackgroundColor",               {0xF2F2F7FF, 0xF2F2F7FF, 0x000000FF, 0x1C1C1EFF}},
    {"labelColor",                                  {0x000000FF, 0x000000FF, 0xFFFFFFFF, 0xFFFFFFFF}},
    {"placeholderTextColor",                        {0x3C3C434C, 0x3C3C434C, 0xEBEBF54C, 0xEBEBF54C}},
    {"quaternaryLabelColor",                        {0x3C3C432D, 0x3C3C432D, 0xEBEBF528, 0xEBEBF528}},
    {"secondaryLabelColor",                         {0x3C3C4399, 0x3C3C4399, 0xEBEBF599, 0xEBEBF599}},
    {"secondarySystemBackgroundColor",              {0xF2F2F7FF, 0xF2F2F7FF, 0x1C1C1EFF, 0x2C2C2EFF}},
    {"secondarySystemGroupedBackgroundColor",       {0xFFFFFFFF, 0xFFFFFFFF, 0x1C1C1EFF, 0x2C2C2EFF}},
    {"systemBackgroundColor",                       {0xFFFFFFFF, 0xFFFFFFFF, 0x000000FF, 0x1C1C1EFF}},
    {"systemGrayColor",                             {0x8E8E93FF, 0x8E8E93FF, 0x8E8E93FF, 0x8E8E93FF}},
    {"systemGroupedBackgroundColor",                {0xF2F2F7FF, 0xF2F2F7FF, 0x000000FF, 0x1C1C1EFF}},
    {"tableBackgroundColor",                        {0xFFFFFFFF, 0xFFFFFFFF, 0x000000FF, 0x1C1C1EFF}},
    {"tableCellDefaultSelectionTintColor",          {0xD1D1D6FF, 0xD1D1D6FF, 0x3A3A3CFF, 0x3A3A3CFF}},
    {"tableCellGroupedBackgroundColor",             {0xFFFFFFFF, 0xFFFFFFFF, 0x1C1C1EFF, 0x2C2C2EFF}},
    {"tableCellGroupedSelectedBackgroundColor",     {0xD1D1D6FF, 0xD1D1D6FF, 0x3A3A3CFF, 0x3A3A3CFF}},
    {"tableCellPlainBackgroundColor",               {0xFFFFFFFF, 0xFFFFFFFF, 0x000000FF, 0x1C1C1EFF}},
    {"tableCellPlainSelectedBackgroundColor",       {0xD1D1D6FF, 0xD1D1D6FF, 0x3A3A3CFF, 0x3A3A3CFF}},
    {"tertiaryLabelColor",                          {0x3C3C434C, 0x3C3C434C, 0xEBEBF54C, 0xEBEBF54C}},
    {"tertiarySystemBackgroundColor",               {0xFFFFFFFF, 0xFFFFFFFF, 0x2C2C2EFF, 0x3A3A3CFF}},
    {"tertiarySystemGroupedBackgroundColor",        {0xF2F2F7FF, 0xF2F2F7FF, 0x2C2C2EFF, 0x3A3A3CFF}},
};

static UIColor *colorFromRGBA(uint32_t value) {
    return [UIColor colorWithRed:(value >> 24) / 255.0
                           green:((value >> 16) & 255) / 255.0
                            blue:((value >> 8) & 255) / 255.0
                           alpha:(value & 255) / 255.0];
}

typedef NSDictionary<NSString *, NSArray<UIColor *> *> PhoneColors;
typedef UIColor *(*ColorResolver)(id, SEL, UITraitCollection *);

static PhoneColors *makePhoneColors(void) {
    NSMutableDictionary *colors = [NSMutableDictionary dictionary];
    for (size_t i = 0; i < sizeof(phonePalette) / sizeof(phonePalette[0]); i++) {
        const uint32_t *rgba = phonePalette[i].rgba;
        colors[@(phonePalette[i].name)] = @[
            colorFromRGBA(rgba[0]), colorFromRGBA(rgba[1]),
            colorFromRGBA(rgba[2]), colorFromRGBA(rgba[3]),
        ];
    }
    // UIKit uses fractional opacity here. Rounding 0.12 to 31/255
    // changes the composited color even on an opaque white background.
    UIColor *light = [UIColor colorWithRed:60/255.0 green:60/255.0 blue:67/255.0 alpha:0.12];
    UIColor *dark = [UIColor colorWithRed:84/255.0 green:84/255.0 blue:88/255.0 alpha:0.5];
    NSArray *separators = @[light, light, dark, dark];
    for (NSString *name in @[@"separatorColor", @"tableSeparatorColor",
                             @"tableSeparatorDarkColor", @"tableSeparatorLightColor"])
        colors[name] = separators;
    return colors.copy;
}

static Method colorMethod(Class target, SEL selector, unsigned arguments) {
    if (!target) return NULL;
    Method method = class_getInstanceMethod(target, selector);
    if (!method || method_getNumberOfArguments(method) != arguments) return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != arguments || signature.methodReturnType[0] != '@') return NULL;
    if (arguments == 3 && [signature getArgumentTypeAtIndex:2][0] != '@') return NULL;
    return method;
}

static void installColorResolver(NSString *className, PhoneColors *colors) {
    Class target = NSClassFromString(className);
    SEL resolve = NSSelectorFromString(@"_resolvedColorWithTraitCollection:");
    SEL getName = NSSelectorFromString(@"_systemColorName");
    Method method = colorMethod(target, resolve, 3);
    if (!method || !colorMethod(target, getName, 2)) {
        fprintf(stderr, "appsim: phone colors unavailable for %s\n", className.UTF8String);
        return;
    }
    ColorResolver original = (ColorResolver)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^UIColor *(id color, UITraitCollection *traits) {
        // UIKit still resolves high-contrast variants and all unlisted names.
        if (traits.accessibilityContrast != UIAccessibilityContrastHigh) {
            NSString *name = ((NSString *(*)(id, SEL))objc_msgSend)(color, getName);
            NSArray<UIColor *> *variants = name ? colors[name] : nil;
            if (variants) {
                NSUInteger index = traits.userInterfaceStyle == UIUserInterfaceStyleDark ? 2 : 0;
                if (traits.userInterfaceLevel == UIUserInterfaceLevelElevated) index++;
                return variants[index];
            }
        }
        return original(color, resolve, traits);
    });
    // Override an inherited resolver only on this class.
    class_replaceMethod(target, resolve, replacement, method_getTypeEncoding(method));
}

// The phone and Catalyst use the same sliding switch but choose different
// defaults. Keep explicit onTintColor values and UIKit's state resolution.
// Use the semantic color so UIKit still resolves appearance and contrast.
static void installSwitchDefault(void) {
    Class target = NSClassFromString(@"UISwitchModernVisualElement");
    SEL selector = NSSelectorFromString(@"_defaultOnTintColor");
    Method method = colorMethod(target, selector, 2);
    if (!method || ![target isSubclassOfClass:UIView.class]) return;
    IMP replacement = imp_implementationWithBlock(^UIColor *(__unused UIView *view) {
        return UIColor.systemGreenColor;
    });
    class_replaceMethod(target, selector, replacement, method_getTypeEncoding(method));
}

// SwiftUI resolves its foreground hierarchy and fills in CoreUI before
// UIKit sees the result. An explicit Color never enters this lookup.
@protocol PhoneStyleCatalog
- (NSInteger)designSystem;
- (NSInteger)colorScheme;
- (NSInteger)contrast;
- (NSInteger)styling;
- (NSString *)_colorNameStringFromNameEnum:(NSInteger)role palette:(NSInteger)palette;
@end

@protocol PhoneStyleColor
- (CGColorRef)cgColor;
- (int)blendMode;
- (NSInteger)displayGamut;
- (instancetype)initWithColor:(CGColorRef)color blendMode:(int)mode displayGamut:(NSInteger)gamut;
@end

// Only recognize the default monochrome desktop colors, with the
// measured opacity of each role. Look up roles by name, not enum index.
static UIColor *phoneStyleColor(PhoneColors *colors, NSString *name, NSInteger scheme, CGColorRef source) {
    if (![name isKindOfClass:NSString.class] || !source || CGColorGetNumberOfComponents(source) != 2 ||
        CGColorSpaceGetModel(CGColorGetColorSpace(source)) != kCGColorSpaceModelMonochrome) return nil;
    const CGFloat *components = CGColorGetComponents(source);
    if (!components || components[0] != scheme || !isfinite(components[1])) return nil;
    static const struct {
        __unsafe_unretained NSString *role;
        uint8_t light, dark;
    } roles[] = {
        {@"labelColor", 216, 216}, {@"secondaryLabelColor", 127, 140},
        {@"tertiaryLabelColor", 66, 63}, {@"quaternaryLabelColor", 25, 25},
        {@"quinaryLabelColor", 12, 12}, {@"primarySystemFillColor", 25, 25},
        {@"secondarySystemFillColor", 20, 20}, {@"tertiarySystemFillColor", 12, 12},
        {@"quaternarySystemFillColor", 7, 7},
    };
    for (size_t i = 0; i < sizeof roles / sizeof roles[0]; i++) {
        if (![name isEqualToString:roles[i].role]) continue;
        CGFloat alpha = scheme ? roles[i].dark : roles[i].light;
        if (fabs(components[1] * 255 - alpha) > .0001) return nil;
        return colors[name][scheme * 2];
    }
    return nil;
}

static PhoneColors *styleColors(PhoneColors *base) {
    NSMutableDictionary *colors = [base mutableCopy];
    UIColor *light = colorFromRGBA(0x3C3C4316), *dark = colorFromRGBA(0xEBEBF514);
    colors[@"quinaryLabelColor"] = @[light, light, dark, dark];
    // Fills use fractional opacity. Resolve the UIKit role directly.
    NSDictionary<NSString *, UIColor *> *fills = @{
        @"primarySystemFillColor": UIColor.systemFillColor,
        @"secondarySystemFillColor": UIColor.secondarySystemFillColor,
        @"tertiarySystemFillColor": UIColor.tertiarySystemFillColor,
        @"quaternarySystemFillColor": UIColor.quaternarySystemFillColor,
    };
    UITraitCollection *day = [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleLight];
    UITraitCollection *night = [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleDark];
    for (NSString *key in fills) {
        light = [fills[key] resolvedColorWithTraitCollection:day];
        dark = [fills[key] resolvedColorWithTraitCollection:night];
        colors[key] = @[light, light, dark, dark];
    }
    return colors.copy;
}

static BOOL styleSignature(Class type, SEL selector, const char *encoding) {
    Method method = type ? class_getInstanceMethod(type, selector) : NULL;
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    return actual && !strcmp(actual, encoding);
}

static void installStyleColors(PhoneColors *base) {
    Class catalog = objc_getClass("CUIDesignLibraryCatalog");
    Class result = objc_getClass("CUIDesignColor");
    SEL lookup = sel_registerName("colorWithName:palette:displayGamut:hierarchyLevel:error:");
    if (!styleSignature(catalog, lookup, "@56@0:8q16q24q32q40^@48") ||
        !styleSignature(catalog, @selector(_colorNameStringFromNameEnum:palette:), "@32@0:8q16q24") ||
        !styleSignature(catalog, @selector(designSystem), "q16@0:8") ||
        !styleSignature(catalog, @selector(colorScheme), "q16@0:8") ||
        !styleSignature(catalog, @selector(contrast), "q16@0:8") ||
        !styleSignature(catalog, @selector(styling), "q16@0:8") ||
        !styleSignature(result, @selector(cgColor), "^{CGColor=}16@0:8") ||
        !styleSignature(result, @selector(blendMode), "i16@0:8") ||
        !styleSignature(result, @selector(displayGamut), "q16@0:8") ||
        !styleSignature(result, @selector(initWithColor:blendMode:displayGamut:),
                        "@36@0:8^{CGColor=}16i24q28")) return;
    PhoneColors *colors = styleColors(base);
    Method method = class_getInstanceMethod(catalog, lookup);
    id (*original)(id, SEL, NSInteger, NSInteger, NSInteger, NSInteger, NSError **) =
        (void *)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id(id<PhoneStyleCatalog> source, NSInteger role,
        NSInteger palette, NSInteger gamut, NSInteger level, NSError **error) {
        id<PhoneStyleColor> value = original(source, lookup, role, palette, gamut, level, error);
        if (object_getClass(source) != catalog || object_getClass(value) != result ||
            palette != 0 || level != 0 || (gamut != 0 && gamut != 1) ||
            source.designSystem != 5 || source.contrast != 0 || source.styling != 0 ||
            value.blendMode != 0 || value.displayGamut != 0) return value;
        NSInteger scheme = source.colorScheme;
        if (scheme != 0 && scheme != 1) return value;
        NSString *name = [source _colorNameStringFromNameEnum:role palette:palette];
        UIColor *color = phoneStyleColor(colors, name, scheme, value.cgColor);
        if (!color) return value;
        id<PhoneStyleColor> adjusted = (id<PhoneStyleColor>)[result alloc];
        return [adjusted initWithColor:color.CGColor blendMode:value.blendMode
                         displayGamut:value.displayGamut] ?: value;
    });
    class_replaceMethod(catalog, lookup, replacement, method_getTypeEncoding(method));
}

__attribute__((constructor)) static void installPhoneColors(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    @autoreleasepool {
        PhoneColors *colors = makePhoneColors();
        installColorResolver(@"UIDynamicSystemColor", colors);
        installColorResolver(@"UIDynamicCatalogSystemColor", colors);
        // Catalyst can route the same semantic name through AppKit even
        // when a scene has phone traits. Keep the override inside UIKit.
        installColorResolver(@"UIMacSystemColor", colors);
        if (!getenv("APPSIM_IPAD")) installStyleColors(colors);
        installSwitchDefault();
    }
}
