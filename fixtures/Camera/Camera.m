// A simulator-only AVFoundation client. Photos, codes and samples stay in memory.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>

#if !TARGET_OS_SIMULATOR
#error This fixture is for simulator builds only.
#endif

static UIColor *tint(void) {
    return [UIColor colorWithRed:.51 green:.94 blue:.80 alpha:1];
}

static UIImage *symbol(NSString *name, CGFloat size) {
    return [UIImage systemImageNamed:name withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightMedium]];
}

// The 9 x 9 patch at (10%, 10%) avoids both the central QR and edge pixels.
static NSString *dominant(const uint8_t *pixels, size_t stride) {
    unsigned red = 0, green = 0, blue = 0;
    for (int y = 0; y < 9; y++, pixels += stride) {
        for (int x = 0; x < 9; x++) {
            blue += pixels[4 * x];
            green += pixels[4 * x + 1];
            red += pixels[4 * x + 2];
        }
    }
    if (red > MAX(green, blue) + 810) return @"red";
    if (blue > MAX(red, green) + 810) return @"blue";
    if (green > MAX(red, blue) + 810) return @"green";
    return @"neutral";
}

static NSString *sampleColor(CVPixelBufferRef buffer, size_t width, size_t height) {
    if (width < 50 || height < 50 || CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return nil;
    const uint8_t *pixels = CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    NSString *color = nil;
    if (pixels && stride >= width * 4)
        color = dominant(pixels + (height / 10 - 4) * stride + (width / 10 - 4) * 4, stride);
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return color;
}

// Require a decodable JPEG whose actual dimensions agree with the capture
// receipt. Sample the decoded image independently of the video delegate.
static UIImage *decodePhoto(AVCapturePhoto *photo, NSString **details) {
    NSData *data = photo.fileDataRepresentation;
    CMVideoDimensions size = photo.resolvedSettings.photoDimensions;
    if (!data.length || size.width < 50 || size.height < 50) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    CFStringRef type = CGImageSourceGetType(source);
    CGImageRef image = type && CFEqual(type, CFSTR("public.jpeg")) &&
        CGImageSourceGetStatus(source) == kCGImageStatusComplete ?
        CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    CFRelease(source);
    if (!image) return nil;
    UIImage *result = nil;
    if (CGImageGetWidth(image) == (size_t)size.width && CGImageGetHeight(image) == (size_t)size.height) {
        CGRect area = CGRectMake(size.width / 10 - 4, size.height / 10 - 4, 9, 9);
        CGImageRef patch = CGImageCreateWithImageInRect(image, area);
        uint8_t bytes[9 * 9 * 4] = {0};
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(bytes, 9, 9, 8, 36, rgb,
            kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
        if (patch && context) {
            CGContextDrawImage(context, CGRectMake(0, 0, 9, 9), patch);
            *details = [NSString stringWithFormat:@"%dx%d · %@", size.width, size.height, dominant(bytes, 36)];
            result = [UIImage imageWithCGImage:image];
        }
        if (context) CGContextRelease(context);
        CGColorSpaceRelease(rgb);
        if (patch) CGImageRelease(patch);
    }
    CGImageRelease(image);
    return result;
}

// A view-backed preview also exercises clients which wrap UIView in SwiftUI.
@interface CameraPreviewView : UIView
@end
@implementation CameraPreviewView
+ (Class)layerClass { return AVCaptureVideoPreviewLayer.class; }
@end

// A thin strip inside the white card, outside the printed QR modules.
static const CGRect margin = {{.203, .495}, {.008, .010}};

static BOOL sameRect(CGRect a, CGRect b) {
    return CGRectContainsRect(CGRectInset(a, -.0001, -.0001), b) &&
        CGRectContainsRect(CGRectInset(b, -.0001, -.0001), a);
}

static BOOL validOverlay(AVCaptureVideoPreviewLayer *layer, AVMetadataMachineReadableCodeObject *code) {
    // Scanner overlays project both the bounding rectangle and the four
    // corners. Check them against the preview's point and region conversions.
    AVMetadataMachineReadableCodeObject *shown = (id)[layer transformedMetadataObjectForMetadataObject:code];
    if (![shown isKindOfClass:AVMetadataMachineReadableCodeObject.class] ||
        ![shown.stringValue isEqual:code.stringValue] ||
        !CGRectContainsRect(CGRectMake(0, 0, 1, 1), code.bounds) ||
        !CGRectContainsPoint(code.bounds, CGPointMake(.5, .5)) || CGRectIntersectsRect(code.bounds, margin) ||
        !sameRect([layer rectForMetadataOutputRectOfInterest:code.bounds], shown.bounds) ||
        !sameRect([layer metadataOutputRectOfInterestForRect:shown.bounds], code.bounds)) return NO;
    NSArray *source = code.corners, *projected = shown.corners;
    if (source.count != 4 || projected.count != 4) return NO;
    for (NSUInteger i = 0; i < 4; i++) {
        CGPoint a, b;
        if (!CGPointMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)source[i], &a) ||
            !CGPointMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)projected[i], &b)) return NO;
        CGPoint point = [layer pointForCaptureDevicePointOfInterest:a];
        CGPoint back = [layer captureDevicePointOfInterestForPoint:b];
        if (hypot(point.x - b.x, point.y - b.y) > .5 || hypot(back.x - a.x, back.y - a.y) > .0001)
            return NO;
    }
    return YES;
}

@interface CameraScreen : UIViewController
    <AVCapturePhotoCaptureDelegate, AVCaptureVideoDataOutputSampleBufferDelegate,
     AVCaptureMetadataOutputObjectsDelegate> {
    AVCaptureSession *_session;
    AVCaptureDevice *_back, *_front;
    AVCaptureDeviceInput *_input;
    AVCapturePhotoOutput *_photos;
    AVCaptureMetadataOutput *_codes;
    AVCaptureVideoDataOutput *_samples;
    AVCaptureVideoPreviewLayer *_layer;
    AVCaptureDeviceRotationCoordinator *_rotation;
    unsigned _previewChanges, _captureChanges;
    CameraPreviewView *_embedded;
    dispatch_queue_t _captureQueue;
    // Only the capture queue updates the staged input and sample count.
    AVCaptureDeviceInput *_pendingInput;
    NSString *_lastSample;
    unsigned _frames;

    UIView *_preview, *_results, *_line;
    CAGradientLayer *_gradient;
    CAShapeLayer *_reticle;
    UILabel *_heading, *_authorization, *_devices, *_position, *_status, *_video;
    UILabel *_interruptions, *_photo, *_qr, *_hint;
    UIImageView *_aperture, *_thumbnail, *_scanner;
    UIButton *_request, *_start, *_flip, *_capture, *_scan;
    UIButton *_mount, *_turn, *_mirror, *_region, *_stage;
    BOOL _viewMode, _staged;
    BOOL _authorized, _asking, _busy, _takingPhoto, _armed, _failed;
    unsigned _began, _ended, _photoCount, _scanCount;
}
@end

static char rotationKey;
static NSString *const previewKey = @"videoRotationAngleForHorizonLevelPreview";
static NSString *const captureKey = @"videoRotationAngleForHorizonLevelCapture";

@implementation CameraScreen

- (void)reportAngles {
    _turn.accessibilityValue = [NSString stringWithFormat:@"%.0f/%.0f %u/%u %ld",
        _rotation.videoRotationAngleForHorizonLevelPreview,
        _rotation.videoRotationAngleForHorizonLevelCapture, _previewChanges, _captureChanges,
        (long)self.view.window.windowScene.effectiveGeometry.interfaceOrientation];
}

- (void)observeValueForKeyPath:(NSString *)key ofObject:(id)object
                       change:(NSDictionary *)change context:(void *)context {
    if (context != &rotationKey) {
        [super observeValueForKeyPath:key ofObject:object change:change context:context];
        return;
    }
    if (!NSThread.isMainThread || [change[NSKeyValueChangeOldKey] isEqual:change[NSKeyValueChangeNewKey]]) return;
    if ([key isEqual:previewKey]) _previewChanges++;
    if ([key isEqual:captureKey]) _captureChanges++;
    [self reportAngles];
}

- (UILabel *)label:(NSString *)name size:(CGFloat)size pill:(BOOL)pill {
    UILabel *label = [UILabel new];
    label.accessibilityIdentifier = name;
    label.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    label.textColor = UIColor.whiteColor;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = .8;
    if (pill) {
        label.textAlignment = NSTextAlignmentCenter;
        label.backgroundColor = [UIColor colorWithWhite:.035 alpha:.77];
        label.layer.cornerRadius = 15;
        label.clipsToBounds = YES;
    }
    [self.view addSubview:label];
    return label;
}

- (UIButton *)button:(NSString *)name action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = name;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}

- (UIButton *)tool:(NSString *)name action:(SEL)action {
    UIButton *button = [self button:name action:action];
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    [button setTitleColor:tint() forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithWhite:.035 alpha:.82];
    button.layer.cornerRadius = 22;
    return button;
}

- (void)style:(UIButton *)button title:(NSString *)title icon:(NSString *)icon {
    UIButtonConfiguration *style = icon ? UIButtonConfiguration.plainButtonConfiguration :
        UIButtonConfiguration.filledButtonConfiguration;
    style.title = title;
    style.baseForegroundColor = icon ? UIColor.whiteColor : tint();
    style.baseBackgroundColor = [tint() colorWithAlphaComponent:.13];
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.buttonSize = UIButtonConfigurationSizeSmall;
    if (icon) {
        style.image = symbol(icon, 23);
        style.imagePlacement = NSDirectionalRectEdgeTop;
        style.imagePadding = 6;
    }
    button.configuration = style;
}

- (UIImageView *)icon:(NSString *)name size:(CGFloat)size {
    UIImageView *view = [[UIImageView alloc] initWithImage:symbol(name, size)];
    view.tintColor = tint();
    view.contentMode = UIViewContentModeCenter;
    view.clipsToBounds = YES;
    view.layer.cornerRadius = 10;
    view.backgroundColor = [tint() colorWithAlphaComponent:.08];
    [self.view addSubview:view];
    return view;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor colorWithRed:.037 green:.050 blue:.073 alpha:1];
    _captureQueue = dispatch_queue_create("org.example.fixture.video", DISPATCH_QUEUE_SERIAL);
    _heading = [self label:nil size:31 pill:NO];
    _heading.text = @"Camera";
    _heading.font = [UIFont systemFontOfSize:31 weight:UIFontWeightBold];
    _devices = [self label:@"devices" size:13 pill:NO];
    _devices.textColor = UIColor.secondaryLabelColor;
    _authorization = [self label:@"authorization" size:13 pill:YES];
    _request = [self button:@"request" action:@selector(requestAccess)];

    _preview = [UIView new];
    _preview.isAccessibilityElement = YES;
    _preview.accessibilityIdentifier = @"preview";
    _preview.accessibilityLabel = @"Camera preview";
    _preview.layer.cornerRadius = 30;
    _preview.layer.cornerCurve = kCACornerCurveContinuous;
    _preview.clipsToBounds = YES;
    [self.view addSubview:_preview];
    _gradient = [CAGradientLayer layer];
    _gradient.colors = @[(id)[UIColor colorWithRed:.14 green:.24 blue:.30 alpha:1].CGColor,
                         (id)[UIColor colorWithRed:.06 green:.08 blue:.13 alpha:1].CGColor];
    _gradient.endPoint = CGPointMake(.8, 1);
    [_preview.layer addSublayer:_gradient];
    _reticle = [CAShapeLayer layer];
    _reticle.fillColor = nil;
    _reticle.lineWidth = 2.5;
    _reticle.lineCap = kCALineCapRound;
    [_preview.layer addSublayer:_reticle];
    _aperture = [self icon:@"camera.aperture" size:60];
    _aperture.backgroundColor = UIColor.clearColor;
    _hint = [self label:nil size:16 pill:NO];
    _hint.textAlignment = NSTextAlignmentCenter;
    _status = [self label:@"session" size:14 pill:YES];
    _position = [self label:@"position" size:14 pill:YES];
    _video = [self label:@"video" size:13 pill:YES];
    _video.text = @"0 frames";
    _interruptions = [self label:@"interruptions" size:13 pill:YES];
    _interruptions.text = @"0 / 0";
    _interruptions.accessibilityHint = @"Interruptions started and ended";

    _mount = [self tool:@"mount" action:@selector(changeMount)];
    _turn = [self tool:@"turn" action:@selector(turn)];
    _mirror = [self tool:@"mirror" action:@selector(mirror)];
    _region = [self tool:@"region" action:@selector(changeRegion)];
    _stage = [self tool:@"stage" action:@selector(flip:)];
    _mount.accessibilityHint = @"Switch the preview between a standalone layer and a view";
    _turn.accessibilityHint = @"Rotate the preview by a quarter turn";
    _mirror.accessibilityHint = @"Reflect the preview horizontally";
    _region.accessibilityHint = @"Switch scanning between the full image and the white margin";
    _stage.accessibilityHint = @"Stage or commit a lens change";
    _start = [self button:@"start" action:@selector(toggleSession)];
    _flip = [self button:@"flip" action:@selector(flip:)];
    [self style:_flip title:@"Flip" icon:@"arrow.triangle.2.circlepath.camera"];
    _capture = [self button:@"capture" action:@selector(capture)];
    _capture.accessibilityLabel = @"Take photo";
    _capture.layer.cornerRadius = 36;
    _capture.layer.borderWidth = 3;
    _capture.layer.borderColor = UIColor.whiteColor.CGColor;
    UIView *shutter = [[UIView alloc] initWithFrame:CGRectMake(7, 7, 58, 58)];
    shutter.userInteractionEnabled = NO;
    shutter.backgroundColor = UIColor.whiteColor;
    shutter.layer.cornerRadius = 29;
    [_capture addSubview:shutter];

    _results = [UIView new];
    _results.backgroundColor = [UIColor colorWithWhite:1 alpha:.065];
    _results.layer.cornerRadius = 22;
    _results.layer.cornerCurve = kCACornerCurveContinuous;
    [self.view addSubview:_results];
    _line = [UIView new];
    _line.backgroundColor = UIColor.separatorColor;
    [self.view addSubview:_line];
    _thumbnail = [self icon:@"photo" size:19];
    _scanner = [self icon:@"qrcode.viewfinder" size:21];
    _photo = [self label:@"photo" size:15 pill:NO];
    _photo.text = @"No photo yet";
    _qr = [self label:@"qr" size:15 pill:NO];
    _qr.text = @"Idle";
    _scan = [self button:@"scan" action:@selector(armScanner)];
    [self refreshAuthorization];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect safe = CGRectInset(UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets), 16, 4);
    BOOL wide = safe.size.width > safe.size.height;
    CGFloat right = CGRectGetMaxX(safe), bottom = CGRectGetMaxY(safe);
    CGFloat width = wide ? 326 : safe.size.width;
    CGFloat x = right - width, y = CGRectGetMinY(safe);
    _heading.frame = CGRectMake(x + 4, y, 126, 38);
    _devices.frame = CGRectMake(x + 5, y + 38, 130, 19);
    _authorization.frame = CGRectMake(right - 202, y + 12, 105, 30);
    _request.frame = CGRectMake(right - 91, y + 5, 91, 44);
    _preview.frame = wide ? CGRectMake(safe.origin.x, y, x - safe.origin.x - 16, safe.size.height) :
        CGRectMake(x, y + 68, width, safe.size.height - 68 - 222);
    CGRect frame = _preview.frame;
    _status.frame = CGRectMake(frame.origin.x + 14, frame.origin.y + 14, 102, 30);
    _position.frame = CGRectMake(CGRectGetMaxX(frame) - 90, frame.origin.y + 14, 76, 30);
    _mount.frame = CGRectMake(CGRectGetMidX(frame) - 31, frame.origin.y + 7, 88, 44);
    _video.frame = CGRectMake(frame.origin.x + 14, CGRectGetMaxY(frame) - 44, frame.size.width - 110, 30);
    _interruptions.frame = CGRectMake(CGRectGetMaxX(frame) - 88, CGRectGetMaxY(frame) - 44, 74, 30);
    CGFloat row = bottom - 207;
    // Keep the lens name and QR visible in the shorter landscape preview.
    CGFloat toolX = wide ? x : frame.origin.x + 14;
    CGFloat toolY = wide ? (CGRectGetMaxY(_devices.frame) + row - 44) / 2 : CGRectGetMaxY(frame) - 96;
    CGFloat toolWidth = ((wide ? width : frame.size.width - 28) - 18) / 4;
    for (UIButton *button in @[_turn, _mirror, _region, _stage]) {
        button.frame = CGRectMake(toolX, toolY, toolWidth, 44);
        button.backgroundColor = wide ? [tint() colorWithAlphaComponent:.13] : _status.backgroundColor;
        toolX += toolWidth + 6;
    }
    _aperture.frame = CGRectMake(CGRectGetMidX(frame) - 40, CGRectGetMidY(frame) - 55, 80, 80);
    _hint.frame = CGRectMake(frame.origin.x + 12, CGRectGetMidY(frame) + 30, frame.size.width - 24, 28);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _gradient.frame = _reticle.frame = _preview.bounds;
    if (_embedded) _embedded.frame = _preview.bounds;
    else _layer.frame = _preview.bounds;
    UIBezierPath *corners = [UIBezierPath bezierPath];
    CGFloat radius = MIN(frame.size.width, frame.size.height) * .29;
    for (int dx = -1; dx <= 1; dx += 2) for (int dy = -1; dy <= 1; dy += 2) {
        CGFloat u = frame.size.width * .5 + dx * radius, v = frame.size.height * .5 + dy * radius;
        [corners moveToPoint:CGPointMake(u - 21 * dx, v)];
        [corners addLineToPoint:CGPointMake(u, v)];
        [corners addLineToPoint:CGPointMake(u, v - 21 * dy)];
    }
    _reticle.path = corners.CGPath;
    [CATransaction commit];
    _start.frame = CGRectMake(x + 10, row, 90, 72);
    _capture.frame = CGRectMake(x + width * .5 - 36, row, 72, 72);
    _flip.frame = CGRectMake(right - 100, row, 90, 72);
    _results.frame = CGRectMake(x, bottom - 120, width, 120);
    _thumbnail.frame = CGRectMake(x + 12, bottom - 110, 40, 40);
    _photo.frame = CGRectMake(x + 64, bottom - 112, width - 76, 44);
    _line.frame = CGRectMake(x + 64, bottom - 60, width - 76, .5);
    _scanner.frame = CGRectMake(x + 12, bottom - 50, 40, 40);
    _qr.frame = CGRectMake(x + 64, bottom - 52, width - 174, 44);
    _scan.frame = CGRectMake(right - 98, bottom - 52, 86, 44);
}

- (void)updateControls {
    BOOL interrupted = _session.isInterrupted;
    BOOL running = _session.isRunning && !interrupted;
    BOOL free = !_busy && !_asking && !_takingPhoto && !_staged;
    _status.text = _failed ? @"Error" : _busy ? @"Updating" : interrupted ? @"Interrupted" :
        _staged ? @"Staged" : running ? @"Running" : _session ? @"Paused" : @"Idle";
    _status.textColor = running ? tint() : UIColor.whiteColor;
    _position.text = !_input ? @"No lens" : _input.device.position == AVCaptureDevicePositionFront ?
        @"Front" : @"Back";
    _hint.text = !_authorized ? @"Allow camera access to begin" :
        _failed ? @"Camera unavailable" : interrupted ? @"Session interrupted" :
        _busy ? @"Preparing preview" : @"Tap Start to preview";
    _aperture.hidden = _hint.hidden = running;
    _layer.hidden = !running;
    _reticle.hidden = !running || !_armed;
    _reticle.strokeColor = tint().CGColor;
    _request.enabled = free;
    _start.enabled = free && _authorized && (_back || _front) && !interrupted;
    _flip.enabled = free && running && _back && _front;
    _capture.enabled = free && running;
    _capture.alpha = _capture.enabled ? 1 : .28;
    _scan.enabled = free && running && !_armed;
    AVCaptureConnection *link = _layer.connection;
    CGFloat angle = link.videoRotationAngle;
    _mount.hidden = !_authorized || _session;
    [_mount setTitle:_viewMode ? @"UIView" : @"Layer" forState:UIControlStateNormal];
    _turn.hidden = _mirror.hidden = _region.hidden = _stage.hidden = !running;
    _turn.enabled = free && [link isVideoRotationAngleSupported:fmod(angle + 90, 360)];
    _mirror.enabled = free && link.isVideoMirroringSupported;
    _region.enabled = free;
    _stage.enabled = !_busy && (_staged || _flip.enabled);
    [_turn setTitle:[NSString stringWithFormat:@"%.0f°", angle] forState:UIControlStateNormal];
    [_mirror setTitle:link.videoMirrored ? @"Mirrored" : @"Mirror" forState:UIControlStateNormal];
    [_region setTitle:_codes.rectOfInterest.size.width < 1 ? @"Margin" : @"Full" forState:UIControlStateNormal];
    [_stage setTitle:_staged ? @"Commit" : @"Stage" forState:UIControlStateNormal];
    [self style:_request title:_authorized ? @"Refresh" : @"Allow" icon:nil];
    [self style:_start title:running ? @"Pause" : @"Start" icon:running ? @"pause.fill" : @"play.fill"];
    [self style:_scan title:_armed ? @"Armed" : _scanCount ? @"Rearm" : @"Scan" icon:nil];
}

- (void)discardSession {
    AVCaptureSession *old = _session;
    if (!old) return;
    [NSNotificationCenter.defaultCenter removeObserver:self name:nil object:old];
    for (NSString *key in @[previewKey, captureKey])
        [_rotation removeObserver:self forKeyPath:key context:&rotationKey];
    _rotation = nil;
    [_samples setSampleBufferDelegate:nil queue:NULL];
    [_codes setMetadataObjectsDelegate:nil queue:NULL];
    if (_embedded) {
        _layer.session = nil;
        [_embedded removeFromSuperview];
        _embedded = nil;
    } else [_layer removeFromSuperlayer];
    _session = nil;
    _input = nil;
    _samples = nil;
    _photos = nil;
    _codes = nil;
    _layer = nil;
    _takingPhoto = _armed = _busy = _failed = _staged = NO;
    _video.text = @"0 frames";
    _qr.text = @"Idle";
    dispatch_async(_captureQueue, ^{
        if (self->_pendingInput) {
            [old commitConfiguration];
            self->_pendingInput = nil;
        }
        [old stopRunning];
    });
}

- (void)refreshAuthorization {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    _authorized = status == AVAuthorizationStatusAuthorized;
    _authorization.text = _authorized ? @"Granted" : status == AVAuthorizationStatusDenied ?
        @"Denied" : status == AVAuthorizationStatusRestricted ? @"Restricted" : @"Undetermined";
    _authorization.textColor = _authorized ? tint() : status == AVAuthorizationStatusNotDetermined ?
        UIColor.secondaryLabelColor : UIColor.systemOrangeColor;
    _back = _front = nil;
    if (_authorized) {
        AVCaptureDeviceType wide = AVCaptureDeviceTypeBuiltInWideAngleCamera;
        AVCaptureDeviceDiscoverySession *discovery = [AVCaptureDeviceDiscoverySession
            discoverySessionWithDeviceTypes:@[wide] mediaType:AVMediaTypeVideo
            position:AVCaptureDevicePositionUnspecified];
        for (AVCaptureDevice *candidate in discovery.devices) {
            AVCaptureDevice *camera = [AVCaptureDevice defaultDeviceWithDeviceType:wide
                mediaType:AVMediaTypeVideo position:candidate.position];
            if (camera.position == AVCaptureDevicePositionBack) _back = camera;
            if (camera.position == AVCaptureDevicePositionFront) _front = camera;
        }
    } else {
        [self discardSession];
    }
    _devices.text = !_authorized ? @"Video preview" : _back && _front ? @"Back + Front" :
        _back ? @"Back only" : _front ? @"Front only" : @"Unavailable";
    [self updateControls];
}

- (void)requestAccess {
    _failed = NO;
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusAuthorized) {
        [self refreshAuthorization];
        return;
    }
    _asking = YES;
    [self updateControls];
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_asking = NO;
            [self refreshAuthorization];
            if (granted != self->_authorized) self->_authorization.text = @"Inconsistent";
        });
    }];
}

- (void)sessionChanged:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_session != note.object) return;
        if ([note.name isEqual:AVCaptureSessionWasInterruptedNotification]) self->_began++;
        if ([note.name isEqual:AVCaptureSessionInterruptionEndedNotification]) self->_ended++;
        if ([note.name isEqual:AVCaptureSessionRuntimeErrorNotification]) {
            // A running session can lose permission without another prompt.
            [self refreshAuthorization];
            self->_failed = YES;
        }
        self->_interruptions.text = [NSString stringWithFormat:@"%u / %u", self->_began, self->_ended];
        [self updateControls];
    });
}

- (void)changeMount {
    _viewMode = !_viewMode;
    [self updateControls];
}

- (BOOL)prepareCamera {
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:_back ?: _front error:NULL];
    if (!input) return NO;
    AVCaptureSession *session = [AVCaptureSession new];
    AVCapturePhotoOutput *photos = [AVCapturePhotoOutput new];
    AVCaptureVideoDataOutput *samples = [AVCaptureVideoDataOutput new];
    AVCaptureMetadataOutput *codes = [AVCaptureMetadataOutput new];
    [session beginConfiguration];
    BOOL ready = [session canSetSessionPreset:AVCaptureSessionPresetPhoto] && [session canAddInput:input];
    if (ready) {
        session.sessionPreset = AVCaptureSessionPresetPhoto;
        [session addInput:input];
        for (AVCaptureOutput *output in @[photos, samples, codes]) {
            if (![session canAddOutput:output]) {
                ready = NO;
                break;
            }
            [session addOutput:output];
        }
    }
    [session commitConfiguration];
    if (!ready || session.inputs.count != 1 || session.outputs.count != 3 ||
        ![photos.availablePhotoCodecTypes containsObject:AVVideoCodecTypeJPEG] ||
        ![codes.availableMetadataObjectTypes containsObject:AVMetadataObjectTypeQRCode]) return NO;
    // Camera libraries assign these even when the camera supports none of them.
    photos.livePhotoCaptureEnabled = photos.livePhotoCaptureSupported;
    photos.depthDataDeliveryEnabled = photos.depthDataDeliverySupported;
    photos.portraitEffectsMatteDeliveryEnabled = photos.portraitEffectsMatteDeliverySupported;
    if (@available(iOS 17.0, *)) {
        photos.fastCapturePrioritizationEnabled = photos.fastCapturePrioritizationSupported;
        photos.responsiveCaptureEnabled = photos.responsiveCaptureSupported;
        photos.autoDeferredPhotoDeliveryEnabled = photos.autoDeferredPhotoDeliverySupported;
    }
    [photos connectionWithMediaType:AVMediaTypeVideo].preferredVideoStabilizationMode =
        AVCaptureVideoStabilizationModeAuto;
    if (photos.livePhotoCaptureEnabled || photos.depthDataDeliveryEnabled ||
        photos.portraitEffectsMatteDeliveryEnabled) return NO;
    samples.alwaysDiscardsLateVideoFrames = YES;
    samples.videoSettings = @{(__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    [samples setSampleBufferDelegate:self queue:_captureQueue];
    [codes setMetadataObjectsDelegate:self queue:dispatch_get_main_queue()];
    codes.metadataObjectTypes = @[AVMetadataObjectTypeQRCode];
    if (_viewMode) {
        CameraPreviewView *view = [[CameraPreviewView alloc] initWithFrame:_preview.bounds];
        view.userInteractionEnabled = NO;
        AVCaptureVideoPreviewLayer *layer = (AVCaptureVideoPreviewLayer *)view.layer;
        layer.session = session;
        if (layer.session != session || layer.connection.videoPreviewLayer != layer) return NO;
        _embedded = view;
        _layer = layer;
        [_preview addSubview:view];
        [_reticle removeFromSuperlayer];
        [_preview.layer addSublayer:_reticle];
    } else {
        _layer = [AVCaptureVideoPreviewLayer layerWithSession:session];
        if (!_layer) return NO;
        _layer.frame = _preview.bounds;
        [_preview.layer insertSublayer:_layer below:_reticle];
    }
    _layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    _rotation = [[AVCaptureDeviceRotationCoordinator alloc] initWithDevice:input.device previewLayer:_layer];
    _previewChanges = _captureChanges = 0;
    for (NSString *key in @[previewKey, captureKey])
        [_rotation addObserver:self forKeyPath:key
                       options:NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew context:&rotationKey];
    [self reportAngles];
    _input = input;
    _session = session;
    _photos = photos;
    _codes = codes;
    _samples = samples;
    for (NSNotificationName name in @[AVCaptureSessionWasInterruptedNotification,
                                       AVCaptureSessionInterruptionEndedNotification,
                                       AVCaptureSessionRuntimeErrorNotification]) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sessionChanged:)
                                                  name:name object:session];
    }
    return YES;
}

- (void)toggleSession {
    [self refreshAuthorization];
    if (!_authorized || _busy) return;
    _failed = !_session && ![self prepareCamera];
    if (_failed) {
        [self updateControls];
        return;
    }
    AVCaptureSession *session = _session;
    BOOL start = !session.isRunning;
    _busy = YES;
    if (start) _video.text = @"0 frames";
    [self updateControls];
    dispatch_async(_captureQueue, ^{
        self->_frames = 0;
        if (start) [session startRunning];
        else [session stopRunning];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_session != session) return;
            self->_busy = NO;
            self->_failed = session.isRunning != start;
            [self updateControls];
        });
    });
}

- (void)turn {
    AVCaptureConnection *link = _layer.connection;
    CGFloat next = fmod(link.videoRotationAngle + 90, 360);
    if ([link isVideoRotationAngleSupported:next]) link.videoRotationAngle = next;
    [self updateControls];
}

- (void)mirror {
    AVCaptureConnection *link = _layer.connection;
    if (!link.isVideoMirroringSupported) return;
    link.automaticallyAdjustsVideoMirroring = NO;
    link.videoMirrored = !link.videoMirrored;
    [self updateControls];
}

- (void)changeRegion {
    _codes.rectOfInterest = _codes.rectOfInterest.size.width < 1 ? CGRectMake(0, 0, 1, 1) : margin;
    [self updateControls];
}

- (void)flip:(UIButton *)sender {
    AVCaptureDevice *device = _input.device.position == AVCaptureDevicePositionBack ? _front : _back;
    AVCaptureDeviceInput *old = _input;
    AVCaptureSession *session = _session;
    BOOL hold = sender == _stage && !_staged;
    _busy = YES;
    [self updateControls];
    dispatch_async(_captureQueue, ^{
        AVCaptureDeviceInput *next = self->_pendingInput;
        if (!next) {
            next = [AVCaptureDeviceInput deviceInputWithDevice:device error:NULL];
            [session beginConfiguration];
            [session removeInput:old];
            if (next && [session canAddInput:next]) [session addInput:next];
            else {
                next = nil;
                if ([session canAddInput:old]) [session addInput:old];
            }
        }
        // Stage and Commit split the same operation as Flip across two
        // taps so observers can inspect the session between them.
        BOOL staged = hold && next;
        self->_pendingInput = staged ? next : nil;
        if (!staged) {
            [session commitConfiguration];
            self->_frames = 0;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_session != session) return;
            self->_busy = NO;
            self->_failed = !next;
            self->_staged = staged;
            if (next && !staged) {
                self->_input = next;
                self->_video.text = @"0 frames";
            }
            [self updateControls];
        });
    });
}

- (void)capture {
    AVCaptureConnection *link = [_photos connectionWithMediaType:AVMediaTypeVideo];
    if (!link || !link.enabled) {
        _photo.text = @"Missing connection";
        return;
    }
    if ([link isVideoRotationAngleSupported:90]) link.videoRotationAngle = 90;
    AVCapturePhotoSettings *settings = _viewMode ? [AVCapturePhotoSettings photoSettings] :
        [AVCapturePhotoSettings photoSettingsWithFormat:@{AVVideoCodecKey: AVVideoCodecTypeJPEG}];
    _takingPhoto = YES;
    _photo.text = @"Capturing";
    [self updateControls];
    [_photos capturePhotoWithSettings:settings delegate:self];
}

- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingPhoto:(AVCapturePhoto *)photo
                error:(NSError *)error {
    NSString *details = nil;
    UIImage *image = error ? nil : decodePhoto(photo, &details);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (output != self->_photos || !self->_takingPhoto) return;
        self->_takingPhoto = NO;
        if (image) {
            self->_thumbnail.contentMode = UIViewContentModeScaleAspectFill;
            self->_thumbnail.image = image;
            self->_photo.text = [NSString stringWithFormat:@"JPEG %u · %@", ++self->_photoCount, details];
        } else {
            self->_photo.text = @"Invalid photo";
        }
        [self updateControls];
    });
}

- (void)captureOutput:(AVCapturePhotoOutput *)output
    didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)settings error:(NSError *)error {
    if (!error) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (output != self->_photos) return;
        self->_takingPhoto = NO;
        self->_photo.text = @"Capture failed";
        [self updateControls];
    });
}

- (void)armScanner {
    _armed = YES;
    _qr.text = @"Scanning";
    [self updateControls];
}

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)objects
    fromConnection:(AVCaptureConnection *)connection {
    if (!_armed || output != _codes) return;
    for (AVMetadataMachineReadableCodeObject *code in objects) {
        if (![code isKindOfClass:AVMetadataMachineReadableCodeObject.class] ||
            ![code.type isEqual:AVMetadataObjectTypeQRCode] || !code.stringValue.length) continue;
        _armed = NO;
        _qr.text = _viewMode && !validOverlay(_layer, code) ? @"Invalid QR geometry" :
            [NSString stringWithFormat:@"QR %u · %@", ++_scanCount, code.stringValue];
        [self updateControls];
        break;
    }
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample
       fromConnection:(AVCaptureConnection *)connection {
    CVPixelBufferRef buffer = CMSampleBufferDataIsReady(sample) ? CMSampleBufferGetImageBuffer(sample) : NULL;
    if (!buffer) return;
    size_t width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer);
    NSString *color = sampleColor(buffer, width, height);
    NSString *info = [NSString stringWithFormat:@"%zux%zu · %@", width, height, color ?: @"invalid"];
    if (![_lastSample isEqual:info]) {
        _lastSample = info;
        _frames = 0;
    }
    // Bound UI churn on a static source. A new color, session or lens starts
    // a new count. Do not retain sample buffers beyond the callback.
    if (_frames == 8) return;
    unsigned count = ++_frames;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (output == self->_samples)
            self->_video.text = [NSString stringWithFormat:@"%u frame%@ · %@", count, count == 1 ? @"" : @"s", info];
    });
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) CameraScreen *camera;
@end

@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.camera = [CameraScreen new];
    self.window.rootViewController = self.camera;
    [self.window makeKeyAndVisible];
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
    if (self.camera.isViewLoaded) [self.camera refreshAuthorization];
}
@end

@interface CameraApp : UIResponder <UIApplicationDelegate>
@end
@implementation CameraApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(CameraApp.class));
    }
}
