#import "camera_source.h"
#import <CoreImage/CoreImage.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#include <math.h>
#include <string.h>

enum {
    FrameStride = AppsimCameraWidth * 4,
    FrameSize = FrameStride * AppsimCameraHeight,
    PoolLimit = 6
};

// Draw in a fixed sRGB bitmap. The two captions sit in the gaps between the
// finder corners, inside both portrait and near-square aspect-fill crops.
static BOOL label(CGContextRef c, NSString *text, CGFloat size, CGFloat x, CGFloat y) {
    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, size, CFSTR("en"));
    if (!font) return NO;
    NSDictionary *attributes = @{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
        (__bridge NSString *)kCTForegroundColorFromContextAttributeName: @YES
    };
    CFRelease(font);
    NSAttributedString *title = [[NSAttributedString alloc] initWithString:text attributes:attributes];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)title);
    if (!line) return NO;
    CGFloat ascent, descent;
    double width = CTLineGetTypographicBounds(line, &ascent, &descent, NULL);
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextSetTextPosition(c, round(x - width / 2), round(y - (ascent - descent) / 2));
    CTLineDraw(line, c);
    CFRelease(line);
    return YES;
}

static BOOL roundedBox(CGContextRef c, CGRect rect, CGFloat radius, CGFloat opacity) {
    CGPathRef path = CGPathCreateWithRoundedRect(rect, radius, radius, NULL);
    if (!path) return NO;
    CGContextSetRGBFillColor(c, 1, 1, 1, opacity);
    CGContextAddPath(c, path);
    CGContextFillPath(c);
    CGPathRelease(path);
    return YES;
}

static BOOL backdrop(CGContextRef c, CGColorSpaceRef space, BOOL front, NSInteger version) {
    // The two plates also have distinct dominant channels near all four
    // corners, including in a JPEG of either lens with a code present.
    const CGFloat blue[] = { .09, .39, .92, 1, .025, .10, .36, 1 };
    const CGFloat red[] = { .92, .24, .20, 1, .40, .045, .15, 1 };
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space, version == 1 ? blue : red, NULL, 2);
    if (!gradient) return NO;
    CGContextDrawLinearGradient(c, gradient, CGPointMake(front ? 600 : 120, AppsimCameraHeight),
                                CGPointMake(front ? 120 : 600, 0),
                                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(gradient);
    CGContextSetRGBStrokeColor(c, 1, 1, 1, .075);
    CGContextSetLineWidth(c, 1);
    for (int x = 0; x < AppsimCameraWidth; x += 60) {
        CGContextMoveToPoint(c, x + .5, 0);
        CGContextAddLineToPoint(c, x + .5, AppsimCameraHeight);
    }
    for (int y = 40; y < AppsimCameraHeight; y += 60) {
        CGContextMoveToPoint(c, 0, y + .5);
        CGContextAddLineToPoint(c, AppsimCameraWidth, y + .5);
    }
    CGContextStrokePath(c);
    return roundedBox(c, CGRectMake(430, 861, 76, 38), 19, .19)
        && label(c, @"Test camera", 34, 310, 880)
        && label(c, version == 1 ? @"V1" : @"V2", 27, 468, 880)
        && label(c, front ? @"Front lens" : @"Rear lens", 34, 360, 400);
}

static void target(CGContextRef c, BOOL front, BOOL hasCode) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, AppsimCameraWidth / 2, AppsimCameraHeight / 2);
    CGContextSetLineCap(c, kCGLineCapRound);
    for (int i = 0; i < 4; i++) {
        CGContextSetRGBStrokeColor(c, 1, 1, 1, .95);
        CGContextSetLineWidth(c, 7);
        CGContextMoveToPoint(c, 182, 246);
        CGContextAddArcToPoint(c, 246, 246, 246, 182, 26);
        CGContextAddLineToPoint(c, 246, 182);
        CGContextStrokePath(c);
        CGContextRotateCTM(c, M_PI_2);
    }
    if (!hasCode) {
        // Concentric focus markings and an off-axis reflection distinguish
        // the two lenses even when the labels are outside the preview crop.
        CGContextSetRGBFillColor(c, .015, .025, .095, .48);
        CGContextFillEllipseInRect(c, CGRectMake(-204, -204, 408, 408));
        CGContextSetRGBStrokeColor(c, 1, 1, 1, .6);
        CGContextSetLineWidth(c, 2);
        for (int radius = 48; radius <= 192; radius += 48) {
            CGContextStrokeEllipseInRect(c, CGRectMake(-radius, -radius, radius * 2, radius * 2));
        }
        for (int i = 0; i < 60; i++) {
            BOOL major = i % 5 == 0;
            CGContextSetLineWidth(c, major ? 4 : 2);
            CGContextMoveToPoint(c, 0, major ? 164 : 176);
            CGContextAddLineToPoint(c, 0, 183);
            CGContextStrokePath(c);
            CGContextRotateCTM(c, M_PI / 30);
        }
        CGContextSetRGBFillColor(c, 1, 1, 1, .9);
        CGContextFillEllipseInRect(c, CGRectMake(-9, -9, 18, 18));
        CGContextSetRGBFillColor(c, 1, 1, 1, .28);
        CGContextFillEllipseInRect(c, CGRectMake(front ? 28 : -88, 30, 60, 60));
        CGContextSetRGBStrokeColor(c, 1, 1, 1, 1);
        CGContextSetLineWidth(c, 5);
        for (int i = 0; i < 4; i++) {
            CGContextMoveToPoint(c, 0, 28);
            CGContextAddLineToPoint(c, 0, 76);
            CGContextStrokePath(c);
            CGContextRotateCTM(c, M_PI_2);
        }
    }
    CGContextRestoreGState(c);
}

static BOOL drawCode(CGContextRef c, NSData *message, CGRect *area) {
    static CIContext *renderer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        renderer = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @YES,
                                                   kCIContextCacheIntermediates: @NO}];
    });
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator" withInputParameters:@{
        @"inputMessage": message, @"inputCorrectionLevel": @"M"
    }];
    CIImage *code = filter.outputImage;
    if (!code || !renderer) return NO;
    CGRect bounds = code.extent;
    if (CGRectIsEmpty(bounds) || CGRectIsInfinite(bounds) || bounds.size.width != bounds.size.height ||
        !(bounds.size.width >= 21 && bounds.size.width <= 177)) return NO;
    CGImageRef image = [renderer createCGImage:code fromRect:bounds];
    if (!image) return NO;
    // Scale complete modules only, with a quiet zone of at least four
    // modules and additional space for the card's rounded corners.
    size_t modules = CGImageGetWidth(image);
    if (modules < 21 || modules > 177 || modules != CGImageGetHeight(image)) {
        CGImageRelease(image);
        return NO;
    }
    size_t scale = 408 / (modules + 8);
    size_t side = scale * modules;
    BOOL ok = scale && roundedBox(c, CGRectMake(144, 424, 432, 432), 24, 1);
    if (ok) {
        CGContextSetShouldAntialias(c, false);
        CGContextSetInterpolationQuality(c, kCGInterpolationNone);
        size_t left = (AppsimCameraWidth - side) / 2;
        size_t bottom = (AppsimCameraHeight - side) / 2;
        CGContextDrawImage(c, CGRectMake(left, bottom, side, side), image);
        *area = CGRectMake(left, AppsimCameraHeight - bottom - side, side, side);
    }
    CGImageRelease(image);
    return ok;
}

// Core Image may include white modules inside its output extent. Inspect
// only the QR bitmap's destination once, after drawing. Each finder pattern
// reaches its corresponding outer edges, so this bounds the whole symbol.
static CGRect darkModuleBounds(const uint8_t *pixels, CGRect area) {
    size_t left = AppsimCameraWidth, top = AppsimCameraHeight, right = 0, bottom = 0;
    size_t xEnd = CGRectGetMaxX(area), yEnd = CGRectGetMaxY(area);
    for (size_t y = area.origin.y; y < yEnd; ++y) {
        const uint8_t *row = pixels + y * FrameStride;
        for (size_t x = area.origin.x; x < xEnd; ++x) {
            if (row[4 * x + 1] >= 128) continue; // opaque black and white BGRA
            left = MIN(left, x);
            top = MIN(top, y);
            right = MAX(right, x + 1);
            bottom = MAX(bottom, y + 1);
        }
    }
    if (right <= left || bottom <= top) return CGRectZero;
    return CGRectMake((CGFloat)left / AppsimCameraWidth, (CGFloat)top / AppsimCameraHeight,
                      (CGFloat)(right - left) / AppsimCameraWidth,
                      (CGFloat)(bottom - top) / AppsimCameraHeight);
}

// One immutable plate per lens in the current configuration. A consumer
// can keep a preview or photo across a source change without sharing any
// writable video buffer with later frames.
@interface AppsimCameraPlate : NSObject
@property(nonatomic, readonly) NSData *pixels;
@property(nonatomic, readonly) CGImageRef image;
@property(nonatomic, readonly) CGRect codeBounds;
- (instancetype)initWithFront:(BOOL)front version:(NSInteger)version message:(NSData *)message input:(CGImageRef)input;
@property(nonatomic, readonly) NSString *detected;
- (NSData *)jpeg;
@end

@implementation AppsimCameraPlate {
    NSData *_jpeg;
}

- (instancetype)initWithFront:(BOOL)front version:(NSInteger)version message:(NSData *)message input:(CGImageRef)input {
    self = [super init];
    if (!self) return nil;
    NSMutableData *pixels = [NSMutableData dataWithLength:FrameSize];
    if (!pixels) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!space) return nil;
    CGBitmapInfo format = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst;
    CGContextRef c = CGBitmapContextCreate(pixels.mutableBytes, AppsimCameraWidth, AppsimCameraHeight,
                                           8, FrameStride, space, format);
    if (c) {
        BOOL rendered = YES;
        if (version == 1 || version == 2) {
            rendered = backdrop(c, space, front, version);
            target(c, front, message != nil);
        } else {
            CGContextSetRGBFillColor(c, 0, 0, 0, 1);
            CGContextFillRect(c, CGRectMake(0, 0, AppsimCameraWidth, AppsimCameraHeight));
            if (input) {
                CGFloat w = CGImageGetWidth(input), h = CGImageGetHeight(input);
                CGFloat scale = MIN(AppsimCameraWidth / w, AppsimCameraHeight / h);
                w *= scale;
                h *= scale;
                CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
                CGContextDrawImage(c, CGRectMake((AppsimCameraWidth - w) / 2,
                    (AppsimCameraHeight - h) / 2, w, h), input);
            }
        }
        CGRect area = CGRectZero;
        if (message) rendered = rendered && drawCode(c, message, &area);
        CGContextRelease(c);
        if (rendered && message) {
            _codeBounds = darkModuleBounds(pixels.bytes, area);
            rendered = !CGRectIsEmpty(_codeBounds);
        }
        if (rendered) {
            CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
            if (provider) {
                _image = CGImageCreate(AppsimCameraWidth, AppsimCameraHeight, 8, 32, FrameStride,
                                       space, format, provider, NULL, false, kCGRenderingIntentDefault);
                CGDataProviderRelease(provider);
            }
        }
    }
    CGColorSpaceRelease(space);
    if (!_image) return nil;
    if (input) {
        CIDetector *reader = [CIDetector detectorOfType:CIDetectorTypeQRCode context:nil
            options:@{CIDetectorAccuracy: CIDetectorAccuracyHigh}];
        if (!reader) return nil;
        for (CIQRCodeFeature *code in [reader featuresInImage:[CIImage imageWithCGImage:_image]]) {
            if (!code.messageString.length || CGRectIsEmpty(code.bounds)) continue;
            _detected = [code.messageString copy];
            _codeBounds = CGRectMake(CGRectGetMinX(code.bounds) / AppsimCameraWidth,
                1 - CGRectGetMaxY(code.bounds) / AppsimCameraHeight,
                CGRectGetWidth(code.bounds) / AppsimCameraWidth,
                CGRectGetHeight(code.bounds) / AppsimCameraHeight);
            break;
        }
    }
    _pixels = pixels;
    return self;
}

- (void)dealloc {
    if (_image) CGImageRelease(_image);
}

- (NSData *)jpeg {
    @synchronized (self) {
        if (!_jpeg) _jpeg = appsim_camera_encode_jpeg(_image, 1);
        return _jpeg;
    }
}
@end

@interface AppsimCameraSource : NSObject
@property(nonatomic, strong) AppsimCameraPlate *custom;
@property(nonatomic) NSInteger version;
@property(nonatomic) NSUInteger revision;
@property(nonatomic, copy) NSString *qr;
@property(nonatomic, copy) NSData *message;
- (AppsimCameraPlate *)plate:(BOOL)front;
@end

@implementation AppsimCameraSource {
    AppsimCameraPlate *_plates[2];
}

- (AppsimCameraPlate *)plate:(BOOL)front {
    if (_custom) return _custom;
    // Rendering never holds the configuration lock. An older render may
    // complete after set, but can populate only its own revision's cache.
    @synchronized (self) {
        NSUInteger index = front ? 1 : 0;
        if (!_plates[index]) {
            _plates[index] = [[AppsimCameraPlate alloc] initWithFront:front
                                                               version:_version message:_message input:NULL];
        }
        return _plates[index];
    }
}
@end

static AppsimCameraSource *current;

static AppsimCameraSource *snapshot(void) {
    @synchronized (AppsimCameraSource.class) {
        if (!current) {
            current = [AppsimCameraSource new];
            current.version = 1;
            current.revision = 1;
        }
        return current;
    }
}

static BOOL publish(AppsimCameraSource *next) {
    @synchronized (AppsimCameraSource.class) {
        NSUInteger revision = current ? current.revision : 1;
        if (revision == NSUIntegerMax) return NO;
        next.revision = revision + 1;
        current = next;
    }
    return YES;
}

AppsimCameraCommit appsim_camera_prepare(NSData *png) {
    CGImageRef input = NULL;
    if (png) {
        if (png.length < 33 || memcmp(png.bytes, "\x89PNG\r\n\x1a\n", 8)) return nil;
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)png, NULL);
        if (!src) return nil;
        NSDictionary *info = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        NSUInteger w = [info[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
        NSUInteger h = [info[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
        if (w && h && w <= 8192 && h <= 8192 && w * h <= 16000000 &&
            CGImageSourceGetCount(src) == 1 && CGImageSourceGetStatus(src) == kCGImageStatusComplete) {
            input = CGImageSourceCreateImageAtIndex(src, 0, NULL);
            if (input && CGImageSourceGetStatusAtIndex(src, 0) != kCGImageStatusComplete) {
                CGImageRelease(input);
                input = NULL;
            }
        }
        CFRelease(src);
        if (!input) return nil;
    }
    AppsimCameraSource *next = [AppsimCameraSource new];
    next.version = input ? 3 : 0;
    next.custom = [[AppsimCameraPlate alloc] initWithFront:NO version:next.version message:nil input:input];
    if (input) CGImageRelease(input);
    if (!next.custom) return nil;
    next.qr = next.custom.detected;
    return ^BOOL{ return publish(next); };
}

BOOL appsim_camera_source_set(NSInteger version, NSString *qr) {
    if (version != 1 && version != 2) return NO;
    if (qr && (![qr isKindOfClass:NSString.class] || !qr.length || qr.length > AppsimCameraQRLimit)) {
        return NO;
    }
    AppsimCameraSource *next = [AppsimCameraSource new];
    if (!next) return NO;
    next.version = version;
    if (qr) {
        next.qr = qr;
        next.message = [next.qr dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
        if (!next.message.length || next.message.length > AppsimCameraQRLimit ||
            memchr(next.message.bytes, 0, next.message.length)) return NO;
    }
    return publish(next);
}

NSInteger appsim_camera_source_version(void) {
    return snapshot().version;
}

NSUInteger appsim_camera_source_revision(void) {
    return snapshot().revision;
}

NSString *appsim_camera_source_qr(void) {
    return snapshot().qr;
}

NSString *appsim_camera_source_code(BOOL front, NSUInteger revision, CGRect *bounds) {
    AppsimCameraSource *source = snapshot();
    *bounds = CGRectZero;
    if (source.revision != revision || !source.qr) return nil;
    AppsimCameraPlate *plate = [source plate:front];
    if (!plate || CGRectIsEmpty(plate.codeBounds)) return nil;
    *bounds = plate.codeBounds;
    return source.qr;
}

CGImageRef appsim_camera_source_image(BOOL front) {
    AppsimCameraPlate *plate = [snapshot() plate:front];
    return plate ? CGImageRetain(plate.image) : NULL;
}

NSData *appsim_camera_source_jpeg(BOOL front) {
    return [[snapshot() plate:front] jpeg];
}

CGImageRef appsim_camera_sensor_image(BOOL front) {
    AppsimCameraPlate *plate = [snapshot() plate:front];
    if (!plate) return NULL;
    CGContextRef c = CGBitmapContextCreate(NULL, AppsimCameraHeight, AppsimCameraWidth, 8, 0,
        CGImageGetColorSpace(plate.image), kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    if (!c) return NULL;
    // Map the upright target back to the unrotated sensor, losslessly.
    CGContextConcatCTM(c, CGAffineTransformMake(0, 1, -1, 0, AppsimCameraHeight, 0));
    CGContextDrawImage(c, CGRectMake(0, 0, AppsimCameraWidth, AppsimCameraHeight), plate.image);
    CGImageRef result = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return result;
}

NSData *appsim_camera_encode_jpeg(CGImageRef image, NSUInteger orientation) {
    if (!image) return nil;
    NSMutableData *bytes = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)bytes, CFSTR("public.jpeg"), 1, NULL);
    if (!destination) return nil;
    NSDictionary *options = @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @.96,
                              (__bridge NSString *)kCGImagePropertyOrientation: @(orientation)};
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)options);
    BOOL encoded = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return encoded && bytes.length ? [bytes copy] : nil;
}

static CVPixelBufferRef newBuffer(void) CF_RETURNS_RETAINED;
static CVPixelBufferRef newBuffer(void) {
    // A single pool bounds outstanding writable frames across both lenses
    // and all source revisions. The preview and JPEG never borrow from it.
    static CVPixelBufferPoolRef pool;
    static NSDictionary *limit;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *format = @{
            (__bridge NSString *)kCVPixelBufferWidthKey: @(AppsimCameraWidth),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(AppsimCameraHeight),
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (__bridge NSString *)kCVPixelBufferBytesPerRowAlignmentKey: @64,
            (__bridge NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
            (__bridge NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
        };
        limit = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @(PoolLimit)};
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)format, &pool)
            != kCVReturnSuccess) pool = NULL;
    });
    CVPixelBufferRef buffer = NULL;
    if (!pool || CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        NULL, pool, (__bridge CFDictionaryRef)limit, &buffer) != kCVReturnSuccess) return NULL;
    return buffer;
}

CVPixelBufferRef appsim_camera_source_frame(BOOL front) {
    NSData *pixels = [snapshot() plate:front].pixels;
    if (pixels.length != FrameSize) return NULL;
    CVPixelBufferRef buffer = newBuffer();
    if (!buffer) return NULL;
    if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    uint8_t *dest = CVPixelBufferGetBaseAddress(buffer);
    BOOL ok = dest && stride >= FrameStride && stride <= CVPixelBufferGetDataSize(buffer) / AppsimCameraHeight;
    if (ok && stride == FrameStride) {
        memcpy(dest, pixels.bytes, FrameSize);
    } else if (ok) {
        const uint8_t *source = pixels.bytes;
        for (size_t y = 0; y < AppsimCameraHeight; y++) {
            memcpy(dest + y * stride, source + y * FrameStride, FrameStride);
            memset(dest + y * stride + FrameStride, 0, stride - FrameStride);
        }
    }
    if (CVPixelBufferUnlockBaseAddress(buffer, 0) != kCVReturnSuccess || !ok) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    CVBufferRemoveAllAttachments(buffer);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    return buffer;
}

CMSampleBufferRef appsim_camera_source_sample(BOOL front, CMTime timestamp) {
    if (!CMTIME_IS_NUMERIC(timestamp) || timestamp.timescale <= 0 || timestamp.value < 0) return NULL;
    CVPixelBufferRef frame = appsim_camera_source_frame(front);
    if (!frame) return NULL;
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateForImageBuffer(NULL, frame, &format);
    if (status == noErr && format) {
        CMSampleTimingInfo timing = { CMTimeMake(1, 10), timestamp, kCMTimeInvalid };
        status = CMSampleBufferCreateReadyWithImageBuffer(NULL, frame, format, &timing, &sample);
    }
    if (format) CFRelease(format);
    CVPixelBufferRelease(frame);
    if (status != noErr && sample) {
        CFRelease(sample);
        return NULL;
    }
    return sample;
}
