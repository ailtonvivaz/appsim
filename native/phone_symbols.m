// Phone-scale symbol lookup for UIKit and SwiftUI on the desktop host.
#import "presentation_method.h"
#import "phone_font_metrics.h"
#include <stdlib.h>

@protocol PhoneVectorGlyph
+ (instancetype)copyFromInstance:(id)source;
- (CGFloat)scale;
- (CGFloat)pointSize;
- (void)_setScale:(CGFloat)scale;
- (void)_setImage:(CGImageRef)image;
@end

@protocol PhoneSymbolCatalog
- (id)_themeStore;
- (NSString *)bundleID;
- (BOOL)_isCoreGlyphsAsset;
@end

// Some system vectors are returned with a 2x fallback even when both
// frameworks request 3x. Change only a private copy. Keeping the original
// bitmap on that copy would just mark the 2x pixels as 3x.
static void installVectorLookup(Class glyph) {
    Class catalog = objc_getClass("CUICatalog");
    Class store = objc_getClass("CUIStructuredThemeStore");
    SEL lookup = sel_registerName("namedVectorGlyphWithName:scaleFactor:deviceIdiom:layoutDirection:"
                                 "glyphContinuousSize:glyphContinuousWeight:glyphPointSize:appearanceName:locale:");
    Method match = presentationMethod(catalog, lookup, "@@dqqddd@@");
    Method clear = presentationMethod(glyph, @selector(_setImage:), "v^");
    if (!match || !clear || !presentationMethod(catalog, @selector(_themeStore), "@") ||
        !presentationMethod(store, @selector(bundleID), "@") ||
        !presentationMethod(object_getClass(glyph), @selector(copyFromInstance:), "@@") ||
        !presentationMethod(glyph, @selector(scale), "d") ||
        !presentationMethod(glyph, @selector(_setScale:), "vd")) return;
    char imageType[64] = {};
    method_getArgumentType(clear, 2, imageType, sizeof imageType);
    if (strcmp(imageType, @encode(CGImageRef))) return;

    id (*original)(id, SEL, id, CGFloat, NSInteger, NSInteger, CGFloat, CGFloat, CGFloat, id, id) =
        (void *)method_getImplementation(match);
    IMP replacement = imp_implementationWithBlock(^id(id target, id name, CGFloat requested, NSInteger idiom,
                                                       NSInteger direction, CGFloat size, CGFloat weight,
                                                       CGFloat points, id appearance, id locale) {
        id<PhoneVectorGlyph> result = original(target, lookup, name, requested, idiom, direction, size,
                                               weight, points, appearance, locale);
        if (requested != 3 || object_getClass(result) != glyph || result.scale != 2) return result;
        id<PhoneSymbolCatalog> theme = [(id<PhoneSymbolCatalog>)target _themeStore];
        if (object_getClass(theme) != store || ![theme.bundleID isEqualToString:@"com.apple.CoreGlyphs"])
            return result;
        id<PhoneVectorGlyph> copy = [(Class<PhoneVectorGlyph>)glyph copyFromInstance:result];
        if (copy == result || object_getClass(copy) != glyph) return result;
        [copy _setScale:requested];
        [copy _setImage:NULL];
        return copy;
    });
    class_replaceMethod(catalog, lookup, replacement, method_getTypeEncoding(match));
}

// An inset set with imageWithAlignmentRectInsets: is an explicit override.
// UIKit carries it into later configurations, even if a button changes the
// point size, scale or weight. Keep the computed value on this rendition
// only. A caller's explicit override on a derived image stays authoritative.
static char symbolInsetKey;

// A system symbol's alignment rectangle follows the ascent and descent of
// the system font. UIKit rounds each separately on the requested pixel grid.
// Only translate the measured desktop pair, in units per 2048-point em.
static void recordInsets(UIImage *image, CGFloat pointSize, CGFloat scale) {
    if (!image.isSymbolImage || !image.hasBaseline || image.scale != scale ||
        !isfinite(pointSize) || pointSize <= 0) return;
    UIEdgeInsets insets = image.alignmentRectInsets, original = insets;
    CGFloat baseline = image.baselineOffsetFromBottom;
    CGFloat ascent = (image.size.height - baseline - insets.top) * scale;
    CGFloat descent = (baseline - insets.bottom) * scale;
    CGFloat unit = pointSize * scale / SystemEm;
    if (!(fabs(ascent - round(DesktopAscent * unit)) < 0.001 && fabs(descent - round(DesktopDescent * unit)) < 0.001))
        return;
    insets.top = image.size.height - baseline - round(PhoneAscent * unit) / scale;
    insets.bottom = baseline - round(PhoneDescent * unit) / scale;
    if (!UIEdgeInsetsEqualToEdgeInsets(original, insets))
        objc_setAssociatedObject(image, &symbolInsetKey, [NSValue valueWithUIEdgeInsets:insets],
                                 OBJC_ASSOCIATION_RETAIN);
}

static void installSymbolAlignment(Class glyph) {
    SEL image = sel_registerName("UIImageWithAsset:configuration:flippedHorizontally:");
    Method draw = presentationMethod(glyph, image, "@@@B");
    SEL insets = @selector(alignmentRectInsets);
    Method getter = presentationMethod(UIImage.class, insets, "R");
    if (!draw || !getter || !presentationMethod(UIImageAsset.class, @selector(_isCoreGlyphsAsset), "B") ||
        !presentationMethod(glyph, @selector(pointSize), "d")) return;
    UIEdgeInsets (*read)(UIImage *, SEL) = (void *)method_getImplementation(getter);
    presentationHook(UIImage.class, insets, "R", ^UIEdgeInsets(UIImage *value) {
        NSValue *record = objc_getAssociatedObject(value, &symbolInsetKey);
        return record ? record.UIEdgeInsetsValue : read(value, insets);
    });
    UIImage *(*original)(id, SEL, id, id, BOOL) = (void *)method_getImplementation(draw);
    IMP replacement = imp_implementationWithBlock(^UIImage *(id<PhoneVectorGlyph> value, id asset,
                                                             UIImageConfiguration *config, BOOL flip) {
        UIImage *result = original(value, image, asset, config, flip);
        if (object_getClass(value) != glyph || ![asset isMemberOfClass:UIImageAsset.class] ||
            ![config isKindOfClass:UIImageConfiguration.class] ||
            ![(id<PhoneSymbolCatalog>)asset _isCoreGlyphsAsset]) return result;
        CGFloat scale = config.traitCollection.displayScale;
        if (scale != 1 && scale != 2 && scale != 3) return result;
        recordInsets(result, value.pointSize, scale);
        return result;
    });
    class_replaceMethod(glyph, image, replacement, method_getTypeEncoding(draw));
}

__attribute__((constructor)) static void installPhoneSymbols(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE") || getenv("APPSIM_IPAD")) return;
    @autoreleasepool {
        Class glyph = objc_getClass("CUINamedVectorGlyph");
        if (!glyph) return;
        installVectorLookup(glyph);
        installSymbolAlignment(glyph);
    }
}
