// Single-line UIKit typography on the phone profiles.
#import "phone_font_metrics.h"
#import "presentation_method.h"
#include <stdlib.h>

typedef struct {
    CGFloat scale, height, ascent; // Extents in physical pixels.
} LabelLine;

static BOOL plainFont(UILabel *label, UIFont *font) {
    NSAttributedString *text = label.attributedText;
    if (!text.length) return NO;
    NSRange span;
    NSDictionary *attrs = [text attributesAtIndex:0 effectiveRange:&span];
    if (span.length != text.length || attrs[NSBaselineOffsetAttributeName] ||
        attrs[NSAttachmentAttributeName] || attrs[NSKernAttributeName]) return NO;
    UIFont *run = attrs[NSFontAttributeName];
    if (run && ![font isEqual:run]) return NO;
    NSParagraphStyle *style = attrs[NSParagraphStyleAttributeName];
    return !style.minimumLineHeight && !style.maximumLineHeight && !style.lineSpacing &&
           (!style.lineHeightMultiple || style.lineHeightMultiple == 1);
}

static BOOL phoneLine(UILabel *label, LabelLine *line) {
    if (!NSThread.isMainThread || label.adjustsFontSizeToFitWidth) return NO;
    UIFont *font = label.font;
    CGFloat size = font.pointSize, scale = label.traitCollection.displayScale;
    // Limit translation to the measured range and the desktop face.
    if (!(size >= 9 && size <= 22) || scale != 3) return NO;
    CGFloat unit = size / SystemEm;
    if (!desktopSystemMetrics(font) || !plainFont(label, font)) return NO;
    *line = (LabelLine){scale, ceil((PhoneAscent + PhoneDescent) * unit * scale),
                        round(PhoneAscent * unit * scale)};
    return YES;
}

// The host can round ascent and descent separately to whole points.
// Reject empty, wrapped and otherwise unrecognized measurements.
static BOOL singleLine(CGSize measured, LabelLine line) {
    return measured.width > 0 && measured.height > 0 &&
           fabs(measured.height * line.scale - line.height) <= 4.0001;
}

static CGSize phoneSize(UILabel *label, CGSize measured) {
    LabelLine line;
    if (phoneLine(label, &line) && singleLine(measured, line)) measured.height = line.height / line.scale;
    return measured;
}

// In a vertical fill stack the constraint solver has the fractional
// positions, but the desktop host can round each origin to a whole point.
// Recover the positions only when every edge agrees with that rounding
// and the measured heights and spacing exactly account for the stack.
static void alignStack(UIStackView *stack) {
    CGFloat scale = stack.traitCollection.displayScale;
    if (scale != 3 || stack.axis != UILayoutConstraintAxisVertical ||
        stack.distribution != UIStackViewDistributionFill || stack.alignment != UIStackViewAlignmentFill ||
        stack.baselineRelativeArrangement || stack.layoutMarginsRelativeArrangement ||
        stack.bounds.origin.y != 0 || !CGAffineTransformIsIdentity(stack.transform)) return;
    NSArray<UIView *> *children = stack.arrangedSubviews;
    if (children.count < 2 || children.count > 256) return;
    CGFloat y = 0, spacing = stack.spacing;
    if (!isfinite(spacing) || spacing < 0 || fabs(spacing * scale - round(spacing * scale)) > .0001)
        return;
    BOOL changed = NO;
    for (UIView *child in children) {
        if (child.hidden || !CGAffineTransformIsIdentity(child.transform) || child.superview != stack ||
            [stack customSpacingAfterView:child] != UIStackViewSpacingUseDefault) return;
        CGRect frame = child.frame;
        CGFloat pixels = frame.size.height * scale;
        if (!(pixels > 0 && fabs(pixels - round(pixels)) < .0001)) return;
        if (fabs(frame.origin.y - y) > .0001) {
            LabelLine line;
            if (fabs(frame.origin.y - round(y)) > .0001 || ![child isKindOfClass:UILabel.class] ||
                !phoneLine((UILabel *)child, &line) || fabs(pixels - line.height) > .0001) return;
            changed = YES;
        }
        y += frame.size.height + spacing;
    }
    if (!changed || fabs(stack.bounds.size.height + spacing - y) > .0001) return;
    y = 0;
    for (UIView *child in children) {
        CGFloat delta = y - child.frame.origin.y;
        if (fabs(delta) > .0001) child.center = CGPointMake(child.center.x, child.center.y + delta);
        y += child.bounds.size.height + spacing;
    }
}

static void installLabels(void) {
    Class type = UILabel.class;
    SEL first = NSSelectorFromString(@"_firstLineBaseline");
    SEL draw = @selector(drawTextInRect:);
    SEL fit = @selector(sizeThatFits:);
    SEL natural = @selector(intrinsicContentSize);
    SEL inner = NSSelectorFromString(@"_intrinsicSizeWithinSize:");
    Method baseline = presentationMethod(type, first, "d");
    Method render = presentationMethod(type, draw, "vF");
    Method measure = presentationMethod(type, fit, "ZZ");
    Method intrinsic = presentationMethod(type, natural, "Z");
    Method constrained = presentationMethod(type, inner, "ZZ");
    SEL top = NSSelectorFromString(@"_firstBaselineOffsetFromTop");
    SEL bottom = NSSelectorFromString(@"_baselineOffsetFromBottom");
    if (!baseline || !render || !measure || !intrinsic || !constrained ||
        !presentationMethod(type, top, "d") || !presentationMethod(type, bottom, "d")) return;

    CGSize (*size)(UILabel *, SEL, CGSize) = (void *)method_getImplementation(measure);
    CGSize (*ideal)(UILabel *, SEL) = (void *)method_getImplementation(intrinsic);
    CGSize (*within)(UILabel *, SEL, CGSize) = (void *)method_getImplementation(constrained);
    CGFloat (*origin)(UILabel *, SEL) = (void *)method_getImplementation(baseline);
    void (*paint)(UILabel *, SEL, CGRect) = (void *)method_getImplementation(render);
    presentationHook(type, fit, "ZZ", ^CGSize(UILabel *label, CGSize proposal) {
        return phoneSize(label, size(label, fit, proposal));
    });
    presentationHook(type, natural, "Z", ^CGSize(UILabel *label) {
        return phoneSize(label, ideal(label, natural));
    });
    presentationHook(type, inner, "ZZ", ^CGSize(UILabel *label, CGSize proposal) {
        return phoneSize(label, within(label, inner, proposal));
    });
    presentationHook(type, draw, "vF", ^void(UILabel *label, CGRect rect) {
        if (CGRectEqualToRect(rect, label.bounds) && !CGRectIsEmpty(rect)) {
            LabelLine line;
            CGSize proposal = CGSizeMake(rect.size.width, CGFLOAT_MAX);
            if (phoneLine(label, &line) && singleLine(size(label, fit, proposal), line)) {
                // UIKit centers a single line and rounds its origin upward.
                // Leave font selection, shaping, tint and clipping to UIKit.
                CGFloat box = round(rect.size.height * line.scale);
                CGFloat target = ceil((box - line.height) / 2) + line.ascent;
                CGFloat offset = target - round(origin(label, first) * line.scale);
                if (box >= line.height && fabs(offset) <= 4) rect.origin.y += offset / line.scale;
            }
        }
        paint(label, draw, rect);
    });
    // Auto Layout reads offsets from the line box, independently of the
    // centered drawing origin. Reuse that box for first and last anchors.
    SEL offsets[] = {top, bottom};
    for (unsigned i = 0; i < 2; i++) {
        SEL offset = offsets[i];
        Method method = presentationMethod(type, offset, "d");
        BOOL fromTop = offset == top;
        CGFloat (*read)(UILabel *, SEL) = (void *)method_getImplementation(method);
        presentationHook(type, offset, "d", ^CGFloat(UILabel *label) {
            CGFloat value = read(label, offset);
            LabelLine line;
            if (!phoneLine(label, &line)) return value;
            if (label.numberOfLines != 1) {
                CGFloat width = label.bounds.size.width;
                // Auto Layout can ask for the anchor before the first
                // frame. Use the label's own width hint when available.
                if (!(width > 0)) width = label.preferredMaxLayoutWidth;
                if (!(width > 0)) width = CGFLOAT_MAX;
                CGSize measured = size(label, fit, CGSizeMake(width, CGFLOAT_MAX));
                if (!singleLine(measured, line)) return value;
            }
            CGFloat target = fromTop ? line.ascent : line.height - line.ascent;
            return fabs(value * line.scale - target) <= 4.0001 ? target / line.scale : value;
        });
    }
    // Some UIKit containers size a label via its text rectangle directly.
    // Measure the same single line as the fitting and baseline paths.
    SEL text = @selector(textRectForBounds:limitedToNumberOfLines:);
    Method bounds = presentationMethod(type, text, "FFq");
    if (bounds) {
        CGRect (*range)(UILabel *, SEL, CGRect, NSInteger) = (void *)method_getImplementation(bounds);
        presentationHook(type, text, "FFq", ^CGRect(UILabel *label, CGRect box, NSInteger count) {
            CGRect rect = range(label, text, box, count);
            if (count == 1 || (count == 0 && label.numberOfLines == 1)) {
                CGSize line = phoneSize(label, rect.size);
                if (line.height <= box.size.height) rect.size = line;
            }
            return rect;
        });
    }
    SEL layout = @selector(layoutSubviews);
    Method arrange = presentationMethod(UIStackView.class, layout, "v");
    if (!arrange) return;
    void (*original)(UIStackView *, SEL) = (void *)method_getImplementation(arrange);
    presentationHook(UIStackView.class, layout, "v", ^void(UIStackView *stack) {
        original(stack, layout);
        alignStack(stack);
    });
}

__attribute__((constructor)) static void installPhoneLabels(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE") || getenv("APPSIM_IPAD")) return;
    @autoreleasepool { installLabels(); }
}
