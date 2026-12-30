// SwiftUI list fitting and drawing on the measured phone profiles.
#import "phone_fidelity.h"
#import "phone_font_metrics.h"
#import "presentation_method.h"

// A hosted UIKit control has a single wrapper view. Keep unrelated
// decorations and transformed controls out of both layout passes.
static UIView *controlWrapper(UIView *host, NSArray<CALayer *> *layers) {
    if (layers.count != 2 && layers.count != 3) return nil;
    UIView *wrapper = (id)layers.lastObject.delegate;
    if (![wrapper isKindOfClass:UIView.class] || wrapper.superview != host ||
        wrapper.layer != layers.lastObject || wrapper.subviews.count != 1 ||
        !CGAffineTransformIsIdentity(wrapper.transform)) return nil;
    UIView *control = wrapper.subviews.firstObject;
    if (![control isMemberOfClass:UISwitch.class] && ![control isMemberOfClass:UIStepper.class]) return nil;
    return wrapper;
}

// In a labeled SwiftUI control the phone uses the label to measure row
// padding. A hidden label alongside a separate Text is a different layout.
static CGFloat inlineControlHeight(UIView *host, NSArray<CALayer *> *layers, CGSize natural,
                                   CGSize proposal, UIFont *body, CGFloat pixel) {
    UIView *wrapper = controlWrapper(host, layers);
    if (!wrapper) return 0;
    UIView *control = wrapper.subviews.firstObject;
    CGRect frame = wrapper.frame;
    CALayer *label = layers[layers.count - 2];
    CGRect text = label.frame;
    if (![NSStringFromClass(label.class) hasSuffix:@"CGDrawingLayer"] ||
        fabs(text.size.height - body.lineHeight) > pixel ||
        CGRectGetMaxX(text) > CGRectGetMinX(frame) ||
        fabs(CGRectGetMidY(text) - CGRectGetMidY(frame)) > pixel ||
        fabs(frame.size.height - control.intrinsicContentSize.height) > pixel ||
        frame.size.height >= proposal.height || host.accessibilityElementCount != 1) return 0;
    if (layers.count == 3) {
        CALayer *symbol = layers.firstObject;
        if (![NSStringFromClass(symbol.class) isEqualToString:@"SwiftUI.ImageLayer"] ||
            CGRectGetMaxX(symbol.frame) > CGRectGetMinX(text) ||
            CGRectGetHeight(symbol.frame) > frame.size.height) return 0;
    }

    // A fixed frame and a padded control can have the same natural height.
    // Ask for a narrower fit. A fixed frame will not grow as the label wraps.
    CGFloat narrow = host.intrinsicContentSize.width - text.size.width / 4;
    if (!(narrow > 0 && narrow < proposal.width)) return 0;
    CGFloat wrapped = [host sizeThatFits:CGSizeMake(narrow, CGFLOAT_MAX)].height;
    if (!(wrapped > natural.height + pixel && isfinite(wrapped))) return 0;
    CGFloat padded = natural.height - frame.size.height + text.size.height;
    NSDirectionalEdgeInsets margins = UIListContentConfiguration.cellConfiguration.directionalLayoutMargins;
    if (fabs(CGRectGetMinY(frame) - margins.top) > pixel ||
        fabs(natural.height - CGRectGetMaxY(frame) - margins.bottom) > pixel) {
        // For custom insets require the same padding on both measurements.
        // A minimum frame can let text wrap but still own the initial height.
        CGFloat step = body.lineHeight + body.leading;
        CGFloat lines = round((wrapped - padded) / step);
        if (!(lines > 0 && fabs(wrapped - padded - lines * step) <= pixel)) return 0;
    }
    return MAX(proposal.height, padded);
}

static BOOL fitsSymbolLabel(NSArray<CALayer *> *layers, CGSize proposal, CGSize natural,
                            UIFont *body, CGFloat pixel) {
    CALayer *symbol = layers.firstObject;
    CGRect image = symbol.frame;
    // On the affected host the fitted height is the symbol plus one
    // body em on each side. A fitting proposal alone is insufficient:
    // even a deliberately tall row can accept a compressed proposal.
    if (![NSStringFromClass(symbol.class) isEqualToString:@"SwiftUI.ImageLayer"] ||
        fabs(natural.height - CGRectGetHeight(image) - 2 * body.pointSize) > pixel ||
        CGRectGetMinY(image) < 0 || CGRectGetMaxY(image) > natural.height ||
        CGRectGetHeight(image) + body.lineHeight > proposal.height) return NO;

    // An offset on the entire label moves both layers without changing
    // its fitting size. Do not interpret a displaced image on its own as
    // the standard label, or change insets on a more complex row.
    if (fabs(CGRectGetMinY(image) - body.pointSize) > pixel ||
        fabs(natural.height - CGRectGetMaxY(image) - body.pointSize) > pixel) {
        CGRect label = layers.lastObject.frame;
        CGFloat slack = fabs(image.size.height - label.size.height) / 2 + pixel;
        if (layers.count != 2 || fabs(CGRectGetMidY(image) - CGRectGetMidY(label)) > slack) return NO;
    }

    // Keep custom heights and multi-line content. Only accept a leading
    // symbol with body text, an optional inline value and a trailing glyph.
    CGFloat previousEnd = CGRectGetMaxX(image);
    for (NSUInteger i = 1; i < layers.count; ++i) {
        CALayer *layer = layers[i];
        CGRect frame = layer.frame;
        if (CGRectGetMinX(frame) < previousEnd || CGRectGetHeight(frame) > body.lineHeight + pixel)
            return NO;
        previousEnd = CGRectGetMaxX(frame);
        if (i > 1 && i == layers.count - 1 && layer.class == symbol.class) continue;
        if (![NSStringFromClass(layer.class) hasSuffix:@"CGDrawingLayer"] ||
            fabs(CGRectGetHeight(frame) - body.lineHeight) > pixel) return NO;
    }
    return YES;
}

// Default 3x SwiftUI list geometry, in points. These values are a
// recognition guard for the measured style, not replacement row sizes.
enum {
    StandardRowHeight = 52,
    StandardTextInset = 20,
    StandardLabelInset = 60,
};

static BOOL isImage(CALayer *layer) {
    return [NSStringFromClass(layer.class) isEqualToString:@"SwiftUI.ImageLayer"];
}

static BOOL plainLayer(CALayer *layer, CGFloat scale) {
    return !layer.hidden && layer.contentsScale == scale && !CGRectIsEmpty(layer.frame) &&
           CATransform3DIsIdentity(layer.transform);
}

static BOOL textDrawing(CALayer *layer) {
    NSString *name = NSStringFromClass(layer.class);
    // A private Swift class may retain its mangled module name.
    return ([name hasPrefix:@"SwiftUI."] || [name hasPrefix:@"_TtC7SwiftUI"]) &&
           [name hasSuffix:@"CGDrawingLayer"];
}

static CGFloat linePixels(UIFont *font, CGFloat scale) {
    return ceil((PhoneAscent + PhoneDescent) * font.pointSize * scale / SystemEm);
}

static void positionLayer(CALayer *layer, CGFloat y) {
    CGFloat delta = y - layer.frame.origin.y;
    if (fabs(delta) < .0001) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.position = CGPointMake(layer.position.x, layer.position.y + delta);
    [CATransaction commit];
}

static BOOL bodyBlock(CALayer *layer, UIFont *body, CGFloat scale) {
    if (!plainLayer(layer, scale) || !textDrawing(layer)) return NO;
    CGFloat step = round((body.lineHeight + body.leading) * scale);
    CGFloat extra = layer.bounds.size.height * scale - linePixels(body, scale);
    return fabs(extra - step) < .0001 || fabs(extra - step * 2) < .0001;
}

// On the desktop, a wrapped label adds an em above its image, while
// its last line keeps the bottom text margin. On the phone, both margins
// belong to the text. Read them independently so asymmetric insets survive.
static CGFloat wrappedLabelHeight(UIView *host, NSArray<CALayer *> *layers, CGSize natural,
                                  CGSize proposal, UIFont *body, UITraitCollection *traits) {
    if (layers.count != 2 || !standardPhoneText(traits) || body.pointSize != 17 ||
        !desktopSystemMetrics(body)) return 0;
    CGFloat scale = traits.displayScale;
    CALayer *image = layers.firstObject, *text = layers.lastObject;
    if (!isImage(image) || !plainLayer(image, scale) || !bodyBlock(text, body, scale) ||
        CGRectGetMaxX(image.frame) > CGRectGetMinX(text.frame) ||
        fabs(CGRectGetMinX(text.frame) - StandardLabelInset) > .0001 ||
        CGRectGetHeight(image.frame) > body.lineHeight + body.leading * 2) return 0;
    NSDirectionalEdgeInsets margins = UIListContentConfiguration.cellConfiguration.directionalLayoutMargins;
    CGFloat top = CGRectGetMinY(image.frame) - body.pointSize + margins.top;
    CGFloat bottom = natural.height - CGRectGetMaxY(text.frame);
    CGFloat height = top + CGRectGetHeight(text.frame) + bottom;
    if (!(top >= 0 && bottom >= 0 && height > StandardRowHeight &&
          height < natural.height && natural.height - height < body.lineHeight / 2)) return 0;
    if (fabs(top - margins.top) > .0001 || fabs(bottom - margins.bottom) > .0001) {
        // A fixed frame can resemble extra padding. Require actual
        // wrapping with the same line advance under a narrower proposal.
        CGFloat narrow = host.intrinsicContentSize.width - text.bounds.size.width / 4;
        if (!(narrow > 0 && narrow < proposal.width)) return 0;
        CGFloat wrapped = [host sizeThatFits:CGSizeMake(narrow, CGFLOAT_MAX)].height;
        CGFloat step = body.lineHeight + body.leading;
        CGFloat lines = round((wrapped - natural.height) / step);
        if (!(lines > 0 && fabs(wrapped - natural.height - lines * step) < .0001)) return 0;
    }
    return height;
}

static CGFloat phoneRowHeight(UICollectionViewCell *cell, CGSize proposal, CGSize natural) {
    if (!(proposal.height > 0 && natural.height > 0 &&
          proposal.width == natural.width) || cell.contentView.subviews.count != 1) return 0;
    if (natural.height <= proposal.height && natural.height <= StandardRowHeight) return 0;
    UIView *host = cell.contentView.subviews.firstObject;
    UITraitCollection *traits = cell.traitCollection;
    if (UIContentSizeCategoryIsAccessibilityCategory(traits.preferredContentSizeCategory) ||
        traits.displayScale <= 0) return 0;
    CGFloat pixel = 1 / traits.displayScale;
    UIFont *body = [UIFont preferredFontForTextStyle:UIFontTextStyleBody
                      compatibleWithTraitCollection:traits];
    [host layoutIfNeeded];
    NSArray<CALayer *> *layers = host.layer.sublayers;
    if (layers.count < 2 || layers.count > 4) return 0;
    // During collapse the proposal may still be the old, taller row.
    CGFloat wrapped = wrappedLabelHeight(host, layers, natural, proposal, body, traits);
    if (wrapped > 0) return wrapped;
    if (natural.height <= proposal.height) return 0;

    CGFloat height = inlineControlHeight(host, layers, natural, proposal, body, pixel);
    BOOL isControl = height > 0;
    if (!isControl) {
        if (!fitsSymbolLabel(layers, proposal, natural, body, pixel)) return 0;
        height = proposal.height;
    }
    if (!(height < natural.height)) return 0;

    // On subsequent passes UIKit can propose the control's previous
    // padded height. The minimum can be smaller than that height.
    CGFloat minimum = [host sizeThatFits:CGSizeMake(proposal.width, 0)].height;
    if (!(minimum > 0 && minimum <= proposal.height + pixel) ||
        (!isControl && fabs(minimum - proposal.height) > pixel)) return 0;
    CGFloat measured = [host sizeThatFits:CGSizeMake(proposal.width, height)].height;
    return fabs(measured - height) <= pixel ? height : 0;
}

// Only reconcile plain body text and system-style labels. Check every
// layer first. Controls, custom insets and unknown drawings disqualify
// the entire row.
static BOOL bodyLayers(NSArray<CALayer *> *layers, NSUInteger first, CGFloat scale,
                       CGFloat midpoint, CGFloat height, CGFloat center) {
    if (first == layers.count) return NO;
    CGFloat inset = first ? StandardLabelInset : StandardTextInset;
    if (fabs(layers[first].frame.origin.x - inset) > .0001) return NO;
    CGFloat end = 0;
    for (NSUInteger i = 0; i < layers.count; i++) {
        CALayer *layer = layers[i];
        CGRect frame = layer.frame;
        if (!plainLayer(layer, scale) || CGRectGetMinX(frame) < end) return NO;
        end = CGRectGetMaxX(frame);
        if (i < first || (i > first && i == layers.count - 1 && isImage(layer))) {
            if (fabs(CGRectGetMidY(frame) * scale - midpoint) > .5001) return NO;
            continue;
        }
        if (!textDrawing(layer) || fabs(frame.size.height * scale - height) > .0001) return NO;
        CGFloat y = frame.origin.y * scale;
        // A tall leading glyph may displace the title by up to four
        // pixels. Plain rows must already be centered or aligned.
        CGFloat minimum = first ? floor(midpoint - height / 2) : center;
        if (fabs(y - round(y)) > .0001 || y < minimum - .0001 || y > center + (first ? 4 : 1) + .0001)
            return NO;
    }
    return YES;
}

// A multi-line symbol is centered on the entire block on the phone.
// With the host's leading image and the last line anchored to opposite
// ends, half the fitting correction appears at each edge. Averaging
// their two proposed text origins recovers the app's actual top inset.
static void alignBlock(NSArray<CALayer *> *layers, UIFont *body, CGFloat scale, CGFloat row) {
    CALayer *text = layers.lastObject;
    if (layers.count > 2 || !bodyBlock(text, body, scale)) return;
    CGFloat height = round(text.bounds.size.height * scale);
    CGFloat top = round(text.frame.origin.y * scale);
    if (layers.count == 1) {
        NSDirectionalEdgeInsets margins = UIListContentConfiguration.cellConfiguration.directionalLayoutMargins;
        if (fabs(text.frame.origin.x - StandardTextInset) > .0001 ||
            fabs(top - margins.top * scale) > .0001 ||
            fabs(row - top - height - margins.bottom * scale) > .0001) return;
    } else {
        CALayer *image = layers.firstObject;
        if (!isImage(image) || !plainLayer(image, scale) ||
            CGRectGetMaxX(image.frame) > CGRectGetMinX(text.frame) ||
            fabs(text.frame.origin.x - StandardLabelInset) > .0001) return;
        CGFloat icon = round(image.bounds.size.height * scale);
        CGFloat y = round(image.frame.origin.y * scale);
        CGFloat margin = UIListContentConfiguration.cellConfiguration.directionalLayoutMargins.top;
        CGFloat extra = round((body.pointSize - margin) * scale);
        if (fabs(top - y) > (body.leading + 1) * scale || icon > height || icon > (body.lineHeight + body.leading * 2) * scale)
            return;
        top = ceil((top + y - extra) / 2);
        if (top < 0 || top + height > row) return;
        positionLayer(image, (top + ceil((height - icon) / 2)) / scale);
    }
    positionLayer(text, (top + phoneBaselineDelta(body, scale)) / scale);
}

// Align a centered label independently of the control's touch bounds.
static BOOL alignControl(UIView *host, NSArray<CALayer *> *layers, UIFont *body, CGFloat scale,
                         CGFloat row, CGFloat line) {
    UIView *wrapper = controlWrapper(host, layers);
    if (!wrapper) return NO;
    CALayer *text = layers[layers.count - 2];
    CGFloat inset = layers.count == 3 ? StandardLabelInset : StandardTextInset;
    if (!plainLayer(text, scale) || !textDrawing(text) ||
        fabs(text.frame.origin.x - inset) > .0001 ||
        CGRectGetMaxX(text.frame) > CGRectGetMinX(wrapper.frame) ||
        fabs(CGRectGetMidY(wrapper.frame) * scale - row / 2) > .5001) return NO;
    if (layers.count == 3) {
        CALayer *image = layers.firstObject;
        if (!isImage(image) || !plainLayer(image, scale) ||
            CGRectGetMaxX(image.frame) > CGRectGetMinX(text.frame) ||
            fabs(CGRectGetMidY(image.frame) * scale - row / 2) > .5001) return NO;
    }
    CGFloat height = text.bounds.size.height * scale;
    CGFloat top = ceil((row - round(height)) / 2);
    if (top < 0 || (fabs(height - line) > .0001 && !bodyBlock(text, body, scale)) ||
        fabs(CGRectGetMinY(text.frame) * scale - top) > .0001) return NO;
    positionLayer(text, (top + phoneBaselineDelta(body, scale)) / scale);
    return YES;
}

// A full-width background can center a label as a unit. SwiftUI on
// the desktop moves the title with the symbol's natural height, even
// when both the image and the background are already centered.
static BOOL centeredButton(NSArray<CALayer *> *layers, CGRect bounds, UIFont *body,
                           CGFloat scale, CGFloat row, CGFloat line) {
    if (layers.count != 3) return NO;
    CALayer *background = layers[0], *image = layers[1], *text = layers[2];
    if (background.class != CALayer.class || !background.backgroundColor ||
        background.contents || background.sublayers.count ||
        !isImage(image) || !textDrawing(text) || !plainLayer(background, scale) ||
        !plainLayer(image, scale) || !plainLayer(text, scale)) return NO;
    CGRect frame = background.frame, icon = image.frame, label = text.frame;
    CGFloat slot = StandardLabelInset - StandardTextInset;
    if (fabs(frame.origin.x - StandardTextInset) > .0001 ||
        fabs(CGRectGetMidX(frame) - CGRectGetMidX(bounds)) > .0001 ||
        fabs(CGRectGetMidY(frame) * scale - row / 2) > .5001 ||
        fabs(CGRectGetMidY(icon) * scale - row / 2) > .5001 ||
        !CGRectContainsRect(frame, icon) || !CGRectContainsRect(frame, label) ||
        CGRectGetMaxX(icon) > CGRectGetMinX(label) ||
        fabs((CGRectGetMidX(label) - slot / 2 - CGRectGetMidX(frame)) * scale) > .5001 ||
        fabs(CGRectGetHeight(label) * scale - line) > .0001) return NO;
    CGFloat top = ceil((row - line) / 2);
    CGFloat y = label.origin.y * scale;
    if (fabs(y - round(y)) > .0001 ||
        fabs(y - top) > ceil(fabs(icon.size.height * scale - line) / 2) + 1) return NO;
    positionLayer(text, (top + phoneBaselineDelta(body, scale)) / scale);
    return YES;
}

static void alignBody(UICollectionViewCell *cell) {
    if (cell.contentView.subviews.count != 1) return;
    UIView *host = cell.contentView.subviews.firstObject;
    UITraitCollection *traits = cell.traitCollection;
    CGFloat scale = traits.displayScale;
    if (!standardPhoneText(traits) || host.bounds.size.height < StandardRowHeight ||
        !CGAffineTransformIsIdentity(host.transform)) return;
    // A cell may finish before its SwiftUI host does, especially after
    // a size category change. Resolve that pending pass before reading
    // the layers. Leave deferred work and reused cells alone.
    [host layoutIfNeeded];
    if (host.bounds.size.height < StandardRowHeight || host.superview != cell.contentView) return;
    NSArray<CALayer *> *layers = host.layer.sublayers;
    if (!layers.count || layers.count > 4) return;
    UIFont *body = [UIFont preferredFontForTextStyle:UIFontTextStyleBody
                      compatibleWithTraitCollection:traits];
    if (body.pointSize != 17 || !desktopSystemMetrics(body)) return;
    CGFloat line = linePixels(body, scale);
    CGFloat row = host.bounds.size.height * scale;
    if (alignControl(host, layers, body, scale, row, line) ||
        centeredButton(layers, host.bounds, body, scale, row, line)) return;
    if (layers.lastObject.bounds.size.height * scale > line + 1) {
        alignBlock(layers, body, scale, row);
        return;
    }
    NSUInteger first = isImage(layers.firstObject) ? 1 : 0;
    CGFloat midpoint = row / 2;
    // Use the leading icon as the anchor for an offset label. Preserve
    // a shared displacement, including when SwiftUI repeats layout.
    if (first && layers.count == 2 && row == StandardRowHeight * scale) {
        CGFloat shift = CGRectGetMidY(layers.firstObject.frame) * scale - midpoint;
        if (fabs(shift) > .5001) midpoint += round(shift);
    }
    CGFloat center = ceil(midpoint - line / 2);
    if (!bodyLayers(layers, first, scale, midpoint, line, center)) return;

    CGFloat text = center + phoneBaselineDelta(body, scale);
    for (NSUInteger i = 0; i < layers.count; i++) {
        CALayer *layer = layers[i];
        CGFloat target = text;
        if (i < first) {
            // Resolve a half-pixel tie only. During fitting the image
            // can still have its natural padding and must stay there.
            if (midpoint != row / 2) continue;
            CGFloat top = midpoint - round(layer.bounds.size.height * scale) / 2;
            if (top == floor(top) || fabs(layer.frame.origin.y * scale - floor(top)) > .0001) continue;
            target = ceil(top);
        } else if (isImage(layer)) continue;
        positionLayer(layer, target / scale);
    }
}

// Section captions use the short footnote style. At the default 3x
// size the host allocates its full 16-point advance for the first line.
// The phone only reserves the rounded font height on that line.
enum { FooterTop = 8, FooterBottom = 6, FooterAdvance = 16 };
static char footerKey;

static UIView *sectionHost(UICollectionViewCell *cell) {
    if (cell.contentView.subviews.count != 1 || !standardPhoneText(cell.traitCollection)) return nil;
    UIView *host = cell.contentView.subviews.firstObject;
    if (!CGAffineTransformIsIdentity(host.transform)) return nil;
    return host;
}

static CALayer *sectionLabel(UIView *host, CGFloat scale) {
    [host layoutIfNeeded];
    NSArray<CALayer *> *layers = host.layer.sublayers;
    CALayer *layer = layers.firstObject;
    if (layers.count != 1 || !plainLayer(layer, scale) || !textDrawing(layer) ||
        fabs(layer.frame.origin.x - StandardTextInset) > .0001) return nil;
    return layer;
}

static UICollectionViewLayoutAttributes *fitSection(UICollectionViewCell *cell,
                                                    UICollectionViewLayoutAttributes *fit) {
    UIView *host = sectionHost(cell);
    if (!host) return fit;
    CGFloat scale = cell.traitCollection.displayScale;
    CALayer *layer = sectionLabel(host, scale);
    objc_setAssociatedObject(host, &footerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!layer) return fit;
    UIFont *font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote
                      compatibleWithTraitCollection:cell.traitCollection];
    if (font.pointSize != 13 || !desktopSystemMetrics(font)) return fit;
    CGFloat height = layer.bounds.size.height;
    CGFloat lines = round(height / FooterAdvance);
    CGFloat delta = phoneBaselineDelta(font, scale) / scale;
    CGFloat y = layer.frame.origin.y;
    if (lines < 1 || lines > 3 || fabs(height - lines * FooterAdvance) > .0001 ||
        (fabs(y - FooterTop) > .0001 && fabs(y - FooterTop - delta) > .0001) ||
        fabs(fit.size.height - height - FooterTop - FooterBottom) > .0001) return fit;
    CGFloat excess = FooterAdvance - linePixels(font, scale) / scale;
    if (fabs(excess * scale - 1) > .0001) return fit;
    UICollectionViewLayoutAttributes *copy = [fit copy];
    copy.size = CGSizeMake(fit.size.width, fit.size.height - excess);
    objc_setAssociatedObject(host, &footerKey, [NSValue valueWithCGSize:copy.size],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return copy;
}

static void alignSection(UICollectionViewCell *cell) {
    UIView *host = sectionHost(cell);
    if (!host) return;
    UITraitCollection *traits = cell.traitCollection;
    CGFloat scale = traits.displayScale;
    NSValue *saved = objc_getAssociatedObject(host, &footerKey);
    BOOL footer = saved && fabs(cell.bounds.size.height - saved.CGSizeValue.height) < .0001 &&
                  fabs(cell.bounds.size.width - saved.CGSizeValue.width) < .0001;
    if (footer && fabs(host.bounds.size.height - saved.CGSizeValue.height) < .0001 &&
        host.bounds.size.height > FooterTop + FooterAdvance + FooterBottom) {
        // Keep the private text host's proposal at its natural height.
        // Shrinking it by one pixel can cause SwiftUI to drop an entire
        // line. The extra pixel stays inside the footer's bottom gap.
        CGRect frame = host.frame;
        frame.size.height += 1 / scale;
        host.frame = frame;
    }
    CALayer *layer = sectionLabel(host, scale);
    if (!layer) return;
    CGFloat y = layer.frame.origin.y;
    UIFontTextStyle style;
    if (footer && fabs(y - FooterTop) < .0001) {
        style = UIFontTextStyleFootnote;
    } else if (!footer && fabs(y - 10) < .0001 &&
               fabs(host.bounds.size.height - layer.bounds.size.height - 20) < .0001) {
        style = UIFontTextStyleHeadline;
    } else return;
    UIFont *font = [UIFont preferredFontForTextStyle:style compatibleWithTraitCollection:traits];
    if (!desktopSystemMetrics(font) ||
        (!footer && fabs(layer.bounds.size.height * scale - linePixels(font, scale)) > .0001)) return;
    positionLayer(layer, y + phoneBaselineDelta(font, scale) / scale);
}

void appsim_phone_install_rows(void) {
    Class type = NSClassFromString(@"SwiftUI.ListCollectionViewCell");
    if (!type || ![type isSubclassOfClass:UICollectionViewCell.class]) return;
    SEL selector = @selector(preferredLayoutAttributesFittingAttributes:);
    Method method = presentationMethod(type, selector, "@@");
    if (!method) return;
    UICollectionViewLayoutAttributes *(*original)(id, SEL, id) = (void *)method_getImplementation(method);
    presentationHook(type, selector, "@@", ^UICollectionViewLayoutAttributes *(
        UICollectionViewCell *cell, UICollectionViewLayoutAttributes *input) {
        CGSize proposal = input.size;
        UICollectionViewLayoutAttributes *fit = original(cell, selector, input);
        if (fit.representedElementCategory != UICollectionElementCategoryCell) return fit;
        CGFloat height = phoneRowHeight(cell, proposal, fit.size);
        if (!(height > 0 && height < fit.size.height)) return fit;
        UICollectionViewLayoutAttributes *adjusted = [fit copy];
        adjusted.size = CGSizeMake(proposal.width, height);
        return adjusted;
    });

    SEL layout = @selector(layoutSubviews);
    Method arrange = presentationMethod(type, layout, "v");
    if (!arrange) return;
    void (*perform)(id, SEL) = (void *)method_getImplementation(arrange);
    presentationHook(type, layout, "v", ^void(UICollectionViewCell *cell) {
        perform(cell, layout);
        alignBody(cell);
    });

    Class header = NSClassFromString(@"SwiftUI.ListCollectionViewHeaderFooter");
    if (!header || ![header isSubclassOfClass:UICollectionViewCell.class]) return;
    Method measure = presentationMethod(header, selector, "@@");
    Method position = presentationMethod(header, layout, "v");
    if (!measure || !position) return;
    UICollectionViewLayoutAttributes *(*size)(id, SEL, id) = (void *)method_getImplementation(measure);
    void (*place)(id, SEL) = (void *)method_getImplementation(position);
    presentationHook(header, selector, "@@", ^UICollectionViewLayoutAttributes *(
        UICollectionViewCell *cell, UICollectionViewLayoutAttributes *input) {
        return fitSection(cell, size(cell, selector, input));
    });
    presentationHook(header, layout, "v", ^void(UICollectionViewCell *cell) {
        place(cell, layout);
        alignSection(cell);
    });
}
