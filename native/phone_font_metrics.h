#pragma once

#import <UIKit/UIKit.h>
#include <math.h>

// Measured design units for the corresponding system faces. Image
// alignment rounds the two extents independently. A text line rounds
// its ascent and takes the ceiling of the combined height.
enum {
    SystemEm = 2048,
    DesktopAscent = 1980, DesktopDescent = 432,
    PhoneAscent = 1950, PhoneDescent = 494,
};

static inline BOOL desktopSystemMetrics(UIFont *font) {
    CGFloat unit = font.pointSize / SystemEm;
    return fabs(font.ascender - DesktopAscent * unit) < .0001 &&
           fabs(font.descender + DesktopDescent * unit) < .0001 &&
           [font.fontName hasPrefix:@".SFNS-"];
}

static inline BOOL standardPhoneText(UITraitCollection *traits) {
    return traits.displayScale == 3 &&
           [traits.preferredContentSizeCategory isEqual:UIContentSizeCategoryLarge];
}

// SwiftUI's desktop drawing rounds the ascent to points. Position
// the line from the phone baseline, which is rounded to pixels.
static inline CGFloat phoneBaselineDelta(UIFont *font, CGFloat scale) {
    return round(PhoneAscent * font.pointSize * scale / SystemEm) - round(font.ascender) * scale;
}
