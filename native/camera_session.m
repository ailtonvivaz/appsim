#import "camera_session.h"
#import "camera_source.h"
#import "phone_fidelity.h"
#import "permission_store.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <math.h>

// This graph has one active wide-angle device and one producer. The render
// queue never waits for UIKit or for an application callback. All graph edits
// and delivery reservations take a short lock, never held while rendering.
@class AppsimCameraSession, AppsimCameraPreview;
static NSObject *graph;
static dispatch_queue_t producer, photoQueue;
static dispatch_source_t clockSource;
static __weak AppsimCameraSession *active;
static BOOL installed, background;
static NSUInteger frames, photos, scans, scannedRevision, outstandingPhotos;
static const CMVideoDimensions dimensions = {AppsimCameraWidth, AppsimCameraHeight};

static BOOL authorized(void) {
    return [appsim_permissions_current()[@"camera"] isEqual:@"granted"];
}

static NSError *cameraError(AVError code) {
    return [NSError errorWithDomain:AVFoundationErrorDomain code:code userInfo:nil];
}

static CMTime captureTime(void) {
    return CMClockGetTime(CMClockGetHostTimeClock());
}

// Metadata and photo objects need the actual framework class hierarchy for
// Swift casts. Their synthetic subclasses own only ordinary ARC properties.
@interface AppsimCameraCode : AVMetadataMachineReadableCodeObject
@property(copy) NSString *payload;
@property CMTime stamp;
@property CGRect region;
@property CGAffineTransform projection;
@end
@implementation AppsimCameraCode
- (AVMetadataObjectType)type { return AVMetadataObjectTypeQRCode; }
- (NSString *)stringValue { return _payload; }
- (CGRect)bounds { return CGRectApplyAffineTransform(_region, _projection); }
- (CMTime)time { return _stamp; }
- (CMTime)duration { return CMTimeMake(1, 10); }
- (NSArray *)corners {
    CGFloat x = CGRectGetMinX(_region), y = CGRectGetMinY(_region);
    CGFloat right = CGRectGetMaxX(_region), bottom = CGRectGetMaxY(_region);
    CGPoint points[] = {{x,y}, {right,y}, {right,bottom}, {x,bottom}};
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:4];
    for (int i = 0; i < 4; ++i) {
        CGPoint p = CGPointApplyAffineTransform(points[i], _projection);
        [result addObject:@{@"X":@(p.x), @"Y":@(p.y)}];
    }
    return [result copy];
}
@end

// The framework accessors dereference capture state these objects do not have.
// Options the synthetic camera lacks read as off and stay off when assigned.
#define CAMERA_OFF(getter, setter) \
    - (BOOL)getter { return NO; } \
    - (void)setter:(BOOL)value {}

@interface AppsimCameraResolved : AVCaptureResolvedPhotoSettings
@property NSUInteger sensorOrientation;
@property int64_t identifier;
@end
@implementation AppsimCameraResolved
- (int64_t)uniqueID { return _identifier; }
- (CMVideoDimensions)photoDimensions {
    return self.sensorOrientation ? (CMVideoDimensions){dimensions.height, dimensions.width} : dimensions;
}
- (NSUInteger)expectedPhotoCount { return 1; }
- (CMVideoDimensions)rawPhotoDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)previewDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)embeddedThumbnailDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)rawEmbeddedThumbnailDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)portraitEffectsMatteDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)dimensionsForSemanticSegmentationMatteOfType:(NSString *)type {
    return (CMVideoDimensions){0, 0};
}
- (CMVideoDimensions)livePhotoMovieDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)deferredPhotoProxyDimensions { return (CMVideoDimensions){0, 0}; }
- (CMTimeRange)photoProcessingTimeRange { return kCMTimeRangeZero; }
- (BOOL)isFlashEnabled { return NO; }
- (BOOL)isRedEyeReductionEnabled { return NO; }
- (BOOL)isStillImageStabilizationEnabled { return NO; }
- (BOOL)isVirtualDeviceFusionEnabled { return NO; }
- (BOOL)isDualCameraFusionEnabled { return NO; }
- (BOOL)isContentAwareDistortionCorrectionEnabled { return NO; }
- (BOOL)isFastCapturePrioritizationEnabled { return NO; }
@end

// AVFoundation's settings factories inspect the default hardware format
// even before a capture starts. Keep their identifiers and options local.
@interface AppsimCameraSettings : AVCapturePhotoSettings
@property int64_t identifier;
@property(copy) NSDictionary *encoding;
@property BOOL unsupported;
@property AVCapturePhotoQualityPrioritization priority;
@end

static AppsimCameraSettings *photoSettings(NSDictionary *format) {
    static int64_t lastIdentifier;
    AppsimCameraSettings *settings = class_createInstance(AppsimCameraSettings.class, 0);
    @synchronized (graph) {
        if (lastIdentifier == INT64_MAX) lastIdentifier = 0;
        settings.identifier = ++lastIdentifier;
    }
    settings.priority = AVCapturePhotoQualityPrioritizationBalanced;
    settings.encoding = format ?: @{AVVideoCodecKey:AVVideoCodecTypeJPEG};
    settings.unsupported = ![settings.encoding[AVVideoCodecKey] isEqual:AVVideoCodecTypeJPEG];
    return settings;
}

@implementation AppsimCameraSettings
- (int64_t)uniqueID { return _identifier; }
- (NSDictionary *)format { return _encoding; }
- (AVFileType)processedFileType { return AVFileTypeJPEG; }
- (OSType)rawPhotoPixelFormatType { return 0; }
- (AVFileType)rawFileType { return nil; }
- (AVCaptureFlashMode)flashMode { return AVCaptureFlashModeOff; }
- (void)setFlashMode:(AVCaptureFlashMode)mode {}
- (AVCapturePhotoQualityPrioritization)photoQualityPrioritization { return self.priority; }
- (void)setPhotoQualityPrioritization:(AVCapturePhotoQualityPrioritization)value { self.priority = value; }
- (BOOL)isHighResolutionPhotoEnabled { return NO; }
- (void)setHighResolutionPhotoEnabled:(BOOL)value {}
- (BOOL)isAutoStillImageStabilizationEnabled { return NO; }
- (void)setAutoStillImageStabilizationEnabled:(BOOL)value {}
- (NSDictionary *)metadata { return @{}; }
- (void)setMetadata:(NSDictionary *)metadata {}
- (CMVideoDimensions)maxPhotoDimensions { return dimensions; }
- (void)setMaxPhotoDimensions:(CMVideoDimensions)value {}
- (NSArray *)availablePreviewPhotoPixelFormatTypes { return @[]; }
- (NSDictionary *)previewPhotoFormat { return nil; }
- (void)setPreviewPhotoFormat:(NSDictionary *)value {}
- (NSDictionary *)rawFileFormat { return nil; }
- (void)setRawFileFormat:(NSDictionary *)value {}
- (NSArray *)virtualDeviceConstituentPhotoDeliveryEnabledDevices { return @[]; }
- (void)setVirtualDeviceConstituentPhotoDeliveryEnabledDevices:(NSArray *)value {}
- (NSArray *)enabledSemanticSegmentationMatteTypes { return @[]; }
- (void)setEnabledSemanticSegmentationMatteTypes:(NSArray *)value {}
- (NSURL *)livePhotoMovieFileURL { return nil; }
- (void)setLivePhotoMovieFileURL:(NSURL *)value {}
- (AVVideoCodecType)livePhotoVideoCodecType { return nil; }
- (void)setLivePhotoVideoCodecType:(AVVideoCodecType)value {}
- (NSArray *)livePhotoMovieMetadata { return @[]; }
- (void)setLivePhotoMovieMetadata:(NSArray *)value {}
- (NSArray *)availableEmbeddedThumbnailPhotoCodecTypes { return @[]; }
- (NSDictionary *)embeddedThumbnailPhotoFormat { return nil; }
- (void)setEmbeddedThumbnailPhotoFormat:(NSDictionary *)value {}
- (NSArray *)availableRawEmbeddedThumbnailPhotoCodecTypes { return @[]; }
- (NSDictionary *)rawEmbeddedThumbnailPhotoFormat { return nil; }
- (void)setRawEmbeddedThumbnailPhotoFormat:(NSDictionary *)value {}
CAMERA_OFF(isAutoRedEyeReductionEnabled, setAutoRedEyeReductionEnabled)
CAMERA_OFF(isAutoVirtualDeviceFusionEnabled, setAutoVirtualDeviceFusionEnabled)
CAMERA_OFF(isAutoDualCameraFusionEnabled, setAutoDualCameraFusionEnabled)
CAMERA_OFF(isDualCameraDualPhotoDeliveryEnabled, setDualCameraDualPhotoDeliveryEnabled)
CAMERA_OFF(isDepthDataDeliveryEnabled, setDepthDataDeliveryEnabled)
CAMERA_OFF(embedsDepthDataInPhoto, setEmbedsDepthDataInPhoto)
CAMERA_OFF(isDepthDataFiltered, setDepthDataFiltered)
CAMERA_OFF(isCameraCalibrationDataDeliveryEnabled, setCameraCalibrationDataDeliveryEnabled)
CAMERA_OFF(isPortraitEffectsMatteDeliveryEnabled, setPortraitEffectsMatteDeliveryEnabled)
CAMERA_OFF(embedsPortraitEffectsMatteInPhoto, setEmbedsPortraitEffectsMatteInPhoto)
CAMERA_OFF(embedsSemanticSegmentationMattesInPhoto, setEmbedsSemanticSegmentationMattesInPhoto)
CAMERA_OFF(isAutoContentAwareDistortionCorrectionEnabled, setAutoContentAwareDistortionCorrectionEnabled)
CAMERA_OFF(isConstantColorEnabled, setConstantColorEnabled)
CAMERA_OFF(isConstantColorFallbackPhotoDeliveryEnabled, setConstantColorFallbackPhotoDeliveryEnabled)
CAMERA_OFF(isShutterSoundSuppressionEnabled, setShutterSoundSuppressionEnabled)
- (id)copyWithZone:(NSZone *)zone {
    AppsimCameraSettings *result = photoSettings(self.encoding);
    result.identifier = self.identifier;
    result.priority = self.priority;
    result.unsupported = self.unsupported;
    return result;
}
@end

@interface AppsimCameraPhoto : AVCapturePhoto
@property(strong) AppsimCameraResolved *settings;
@property(strong) NSData *data;
@property(strong) id image;
@property CMTime stamp;
@end
@implementation AppsimCameraPhoto
- (AVCaptureResolvedPhotoSettings *)resolvedSettings { return _settings; }
- (NSInteger)photoCount { return 1; }
- (CMTime)timestamp { return _stamp; }
- (NSData *)fileDataRepresentation { return _data; }
- (CGImageRef)CGImageRepresentation { return (__bridge CGImageRef)_image; }
- (CGImageRef)previewCGImageRepresentation { return NULL; }
- (CVPixelBufferRef)pixelBuffer { return NULL; }
- (CVPixelBufferRef)previewPixelBuffer { return NULL; }
- (BOOL)isRawPhoto { return NO; }
- (NSDictionary *)embeddedThumbnailPhotoFormat { return nil; }
- (AVDepthData *)depthData { return nil; }
- (AVPortraitEffectsMatte *)portraitEffectsMatte { return nil; }
- (AVSemanticSegmentationMatte *)semanticSegmentationMatteForType:(NSString *)type { return nil; }
- (AVCameraCalibrationData *)cameraCalibrationData { return nil; }
- (AVCaptureDeviceType)sourceDeviceType { return AVCaptureDeviceTypeBuiltInWideAngleCamera; }
- (CVPixelBufferRef)constantColorConfidenceMap { return NULL; }
- (float)constantColorCenterWeightedMeanConfidenceLevel { return 0; }
- (BOOL)isConstantColorFallbackPhoto { return NO; }
- (NSData *)fileDataRepresentationWithCustomizer:(id)customizer { return _data; }
- (AVCaptureBracketedStillImageSettings *)bracketSettings { return nil; }
- (NSInteger)sequenceCount { return 0; }
- (NSDictionary *)metadata {
    CMVideoDimensions size = _settings.photoDimensions;
    return @{@"PixelWidth":@(size.width), @"PixelHeight":@(size.height),
             @"Orientation":@(_settings.sensorOrientation ?: 1)};
}
@end

@interface AppsimCameraFormat : AVCaptureDeviceFormat
@end
@implementation AppsimCameraFormat
- (AVMediaType)mediaType { return AVMediaTypeVideo; }
- (CMFormatDescriptionRef)formatDescription {
    static CMVideoFormatDescriptionRef format;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CMVideoFormatDescriptionCreate(NULL, kCVPixelFormatType_32BGRA, dimensions.width,
                                       dimensions.height, NULL, &format);
    });
    return format;
}
- (NSArray *)supportedMaxPhotoDimensions { return @[[NSValue valueWithCMVideoDimensions:dimensions]]; }
- (CMVideoDimensions)highResolutionStillImageDimensions { return dimensions; }
- (NSArray *)videoSupportedFrameRateRanges { return @[]; }
- (CGFloat)videoMaxZoomFactor { return 1; }
- (CGFloat)videoZoomFactorUpscaleThreshold { return 1; }
- (BOOL)isVideoStabilizationSupported { return NO; }
- (BOOL)isVideoStabilizationModeSupported:(AVCaptureVideoStabilizationMode)mode {
    return mode == AVCaptureVideoStabilizationModeOff;
}
@end

@interface AppsimCameraDevice : AVCaptureDevice
@property AVCaptureDevicePosition lens;
@end
@implementation AppsimCameraDevice
- (AVCaptureDevicePosition)position { return _lens; }
- (NSString *)uniqueID {
    return _lens == AVCaptureDevicePositionFront ? @"appsim.synthetic.front" : @"appsim.synthetic.back";
}
- (NSString *)modelID { return @"appsim.synthetic"; }
- (NSString *)localizedName {
    return _lens == AVCaptureDevicePositionFront ? @"Front Camera" : @"Back Camera";
}
- (AVCaptureDeviceType)deviceType { return AVCaptureDeviceTypeBuiltInWideAngleCamera; }
- (BOOL)hasMediaType:(AVMediaType)type { return [type isEqual:AVMediaTypeVideo]; }
- (BOOL)isConnected { return YES; }
- (BOOL)isSuspended { return NO; }
- (BOOL)isVirtualDevice { return NO; }
- (NSArray *)constituentDevices { return @[]; }
- (NSArray *)virtualDeviceSwitchOverVideoZoomFactors { return @[]; }
- (AVCaptureDeviceFormat *)activeFormat {
    static AppsimCameraFormat *format;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ format = class_createInstance(AppsimCameraFormat.class, 0); });
    return format;
}
- (void)setActiveFormat:(AVCaptureDeviceFormat *)format {}
- (NSArray *)formats { return @[self.activeFormat]; }
- (CMTime)activeVideoMinFrameDuration { return CMTimeMake(1, 10); }
- (CMTime)activeVideoMaxFrameDuration { return CMTimeMake(1, 10); }
- (void)setActiveVideoMinFrameDuration:(CMTime)duration {}
- (void)setActiveVideoMaxFrameDuration:(CMTime)duration {}
- (BOOL)hasFlash { return NO; }
- (BOOL)hasTorch { return NO; }
- (BOOL)isTorchAvailable { return NO; }
- (BOOL)isFlashModeSupported:(AVCaptureFlashMode)mode { return mode == AVCaptureFlashModeOff; }
- (BOOL)isTorchModeSupported:(AVCaptureTorchMode)mode { return mode == AVCaptureTorchModeOff; }
- (AVCaptureFlashMode)flashMode { return AVCaptureFlashModeOff; }
- (void)setFlashMode:(AVCaptureFlashMode)mode {}
- (AVCaptureFocusMode)focusMode { return AVCaptureFocusModeLocked; }
- (void)setFocusMode:(AVCaptureFocusMode)mode {}
- (NSInteger)minimumFocusDistance { return -1; }
- (AVCaptureTorchMode)torchMode { return AVCaptureTorchModeOff; }
- (void)setTorchMode:(AVCaptureTorchMode)mode {}
- (BOOL)setTorchModeOnWithLevel:(float)level error:(NSError **)error {
    if (error) *error = cameraError(AVErrorDeviceNotConnected);
    return NO;
}
- (BOOL)isFocusModeSupported:(AVCaptureFocusMode)mode { return NO; }
- (BOOL)isExposureModeSupported:(AVCaptureExposureMode)mode { return NO; }
- (BOOL)isFocusPointOfInterestSupported { return NO; }
- (BOOL)isExposurePointOfInterestSupported { return NO; }
- (BOOL)lockForConfiguration:(NSError **)error {
    if (authorized()) return YES;
    if (error) *error = cameraError(AVErrorApplicationIsNotAuthorizedToUseDevice);
    return NO;
}
- (void)unlockForConfiguration {}
- (CGFloat)videoZoomFactor { return 1; }
- (CGFloat)minAvailableVideoZoomFactor { return 1; }
- (CGFloat)maxAvailableVideoZoomFactor { return 1; }
- (void)setVideoZoomFactor:(CGFloat)value {}
- (BOOL)supportsAVCaptureSessionPreset:(AVCaptureSessionPreset)preset { return preset.length > 0; }
@end

static NSArray *devices(NSArray *types, AVMediaType media, AVCaptureDevicePosition position) {
    if ((media && ![media isEqual:AVMediaTypeVideo]) ||
        (types && ![types containsObject:AVCaptureDeviceTypeBuiltInWideAngleCamera])) return @[];
    static NSArray *both;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AppsimCameraDevice *back = class_createInstance(AppsimCameraDevice.class, 0);
        AppsimCameraDevice *front = class_createInstance(AppsimCameraDevice.class, 0);
        back.lens = AVCaptureDevicePositionBack;
        front.lens = AVCaptureDevicePositionFront;
        both = @[back, front];
    });
    if (position == AVCaptureDevicePositionUnspecified) return both;
    if (position == AVCaptureDevicePositionBack) return @[both[0]];
    if (position == AVCaptureDevicePositionFront) return @[both[1]];
    return @[];
}

// The simulated phone rotates its interface and device together. The
// sensor is landscape-right at zero degrees, like the preview connection.
// Initialize from the launch profile even if the first request is made on
// a session queue before the first orientation-change notification.
@interface AppsimCameraRotation : AVCaptureDeviceRotationCoordinator
@property(weak) AVCaptureDevice *camera;
@property(weak) CALayer *layer;
@property CGFloat angle;
@end

static NSHashTable<AppsimCameraRotation *> *coordinators;
static CGFloat horizonAngle;

@implementation AppsimCameraRotation
- (instancetype)initWithDevice:(AVCaptureDevice *)device previewLayer:(CALayer *)layer {
    if (![device isKindOfClass:AppsimCameraDevice.class]) return nil;
    _camera = device;
    _layer = layer;
    @synchronized (graph) {
        _angle = horizonAngle;
        [coordinators addObject:self];
    }
    return self;
}
- (AVCaptureDevice *)device { return self.camera; }
- (CALayer *)previewLayer { return self.layer; }
- (CGFloat)videoRotationAngleForHorizonLevelPreview { return self.layer ? self.angle : 0; }
- (CGFloat)videoRotationAngleForHorizonLevelCapture { return self.angle; }

- (void)turnTo:(CGFloat)angle {
    if (self.angle == angle) return;
    CALayer *layer = self.layer;
    NSString *preview = NSStringFromSelector(@selector(videoRotationAngleForHorizonLevelPreview));
    NSString *capture = NSStringFromSelector(@selector(videoRotationAngleForHorizonLevelCapture));
    if (layer) [self willChangeValueForKey:preview];
    [self willChangeValueForKey:capture];
    self.angle = angle;
    [self didChangeValueForKey:capture];
    if (layer) [self didChangeValueForKey:preview];
}
@end

static void updateHorizon(void) {
    UIInterfaceOrientation orientation = appsim_interface_orientation();
    CGFloat angle = orientation == UIInterfaceOrientationLandscapeRight ? 0 :
                    orientation == UIInterfaceOrientationLandscapeLeft ? 180 : 90;
    NSArray *live;
    @synchronized (graph) {
        if (horizonAngle == angle) return;
        horizonAngle = angle;
        live = coordinators.allObjects;
    }
    // KVO observers can synchronously reconfigure the capture graph.
    for (AppsimCameraRotation *item in live) [item turnTo:angle];
}

@interface AppsimCameraDiscovery : AVCaptureDeviceDiscoverySession
@property(copy) NSArray *matches;
@end
@implementation AppsimCameraDiscovery
- (NSArray *)devices { return _matches; }
- (NSArray *)supportedMultiCamDeviceSets { return @[]; }
@end

@interface AppsimCameraInput : AVCaptureDeviceInput
@property(strong) AppsimCameraDevice *camera;
@property(weak) AppsimCameraSession *owner;
@end
@implementation AppsimCameraInput
- (instancetype)initWithDevice:(AVCaptureDevice *)device error:(NSError **)error {
    if (![device isKindOfClass:AppsimCameraDevice.class] || !authorized()) {
        if (error) *error = cameraError(AVErrorApplicationIsNotAuthorizedToUseDevice);
        return nil;
    }
    _camera = (AppsimCameraDevice *)device;
    return self;
}
- (AVCaptureDevice *)device { return _camera; }
- (NSArray *)ports { return @[]; }
@end

@interface AppsimCameraConnection : AVCaptureConnection
@property(weak) AppsimCameraSession *owner;
@property(weak) AVCaptureOutput *sink;
@property(weak) AppsimCameraPreview *preview;
@property BOOL disabled;
@property NSUInteger turns;
@property NSUInteger sensorOrientation;
@property BOOL mirror;
@property BOOL followsLens;
@end

// The output graph holds its connections strongly. The connections refer
// back weakly so discarding the view and session stops the producer.
@protocol AppsimCameraSink <NSObject>
@property(strong) AppsimCameraConnection *link;
@end

#define CAMERA_CONNECTION \
    @synthesize link = _link; \
    - (NSArray *)connections { id link = self.link; return link ? @[link] : @[]; } \
    - (AVCaptureConnection *)connectionWithMediaType:(AVMediaType)type { \
        return [type isEqual:AVMediaTypeVideo] ? self.link : nil; \
    }

@interface AppsimCameraVideo : AVCaptureVideoDataOutput <AppsimCameraSink>
@property(weak) id<AVCaptureVideoDataOutputSampleBufferDelegate> receiver;
@property(strong) dispatch_queue_t queue;
@property BOOL pending;
@property NSUInteger subscription;
@property BOOL discard;
@property(copy) NSDictionary *settings;
@end
@implementation AppsimCameraVideo
CAMERA_CONNECTION
- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                          queue:(dispatch_queue_t)queue {
    @synchronized (graph) {
        if (self.receiver == delegate && self.queue == queue) return;
        self.receiver = delegate;
        self.queue = queue;
        self.subscription++;
        self.pending = NO;
    }
}
- (id<AVCaptureVideoDataOutputSampleBufferDelegate>)sampleBufferDelegate { return self.receiver; }
- (dispatch_queue_t)sampleBufferCallbackQueue { return self.queue; }
- (BOOL)alwaysDiscardsLateVideoFrames { return self.discard; }
- (void)setAlwaysDiscardsLateVideoFrames:(BOOL)discard { self.discard = discard; }
- (NSArray *)availableVideoPixelFormatTypes { return @[@(kCVPixelFormatType_32BGRA)]; }
- (NSDictionary *)videoSettings {
    return self.settings ?: @{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA)};
}
- (void)setVideoSettings:(NSDictionary *)settings { self.settings = settings; }
@end

@interface AppsimCameraMetadata : AVCaptureMetadataOutput <AppsimCameraSink>
@property(weak) id<AVCaptureMetadataOutputObjectsDelegate> receiver;
@property(strong) dispatch_queue_t queue;
@property(copy) NSArray *types;
@property CGRect region;
@property BOOL pending;
@property NSUInteger subscription;
@end
@implementation AppsimCameraMetadata
CAMERA_CONNECTION
- (void)setMetadataObjectsDelegate:(id<AVCaptureMetadataOutputObjectsDelegate>)delegate
                             queue:(dispatch_queue_t)queue {
    @synchronized (graph) {
        if (self.receiver == delegate && self.queue == queue) return;
        self.receiver = delegate;
        self.queue = queue;
        self.subscription++;
        self.pending = NO;
    }
}
- (id<AVCaptureMetadataOutputObjectsDelegate>)metadataObjectsDelegate { return self.receiver; }
- (dispatch_queue_t)metadataObjectsCallbackQueue { return self.queue; }
- (NSArray *)availableMetadataObjectTypes { return @[AVMetadataObjectTypeQRCode]; }
- (NSArray *)metadataObjectTypes { return self.types; }
- (void)setMetadataObjectTypes:(NSArray *)types {
    self.types = [types containsObject:AVMetadataObjectTypeQRCode] ? @[AVMetadataObjectTypeQRCode] : @[];
}
- (CGRect)rectOfInterest { return self.region; }
- (void)setRectOfInterest:(CGRect)region {
    CGRect clipped = CGRectZero;
    if (isfinite(region.origin.x) && isfinite(region.origin.y) &&
        isfinite(region.size.width) && isfinite(region.size.height) &&
        region.size.width > 0 && region.size.height > 0)
        clipped = CGRectIntersection(region, CGRectMake(0, 0, 1, 1));
    self.region = CGRectIsEmpty(clipped) ? CGRectZero : clipped;
}
@end

@interface AppsimCameraStill : AVCapturePhotoOutput <AppsimCameraSink>
@end
@interface AppsimCameraPreview : AVCaptureVideoPreviewLayer
@property(strong) AppsimCameraSession *owner;
@property(strong) AppsimCameraConnection *link;
@property(strong) CALayer *picture;
@property(copy) AVLayerVideoGravity gravity;
@property NSUInteger displayVersion;
- (void)clearBinding;
- (void)updateProjection;
- (void)show:(id)image;
@end

@interface AppsimCameraSession : AVCaptureSession
@property(strong) AppsimCameraInput *input;
@property(strong) NSMutableArray<AVCaptureOutput<AppsimCameraSink> *> *sinks;
@property(strong) NSHashTable<AppsimCameraPreview *> *previews;
@property(copy) NSString *preset;
@property BOOL started;
@property BOOL paused;
@property NSUInteger depth;
@property AVCaptureDevicePosition committedPosition;
@property NSUInteger generation;
@property NSUInteger renderedGeneration;
@property NSUInteger renderedRevision;
@property BOOL previewPending;
- (void)produce;
- (void)clearPreviews;
@end

@implementation AppsimCameraConnection
- (NSArray *)inputPorts { return @[]; }
- (AVCaptureOutput *)output { return self.sink; }
- (AVCaptureVideoPreviewLayer *)videoPreviewLayer { return self.preview; }
- (BOOL)isEnabled { return !self.disabled; }
- (void)setEnabled:(BOOL)value {
    @synchronized (graph) { self.disabled = !value; self.owner.generation++; }
}
- (BOOL)isActive {
    AppsimCameraSession *owner = self.owner;
    return !self.disabled && owner.started && !owner.paused &&
        owner.committedPosition != AVCaptureDevicePositionUnspecified;
}
// Preview rotates the layer. Still capture can also carry rotation in
// EXIF, while the BGRA video stream always uses upright portrait pixels.
- (BOOL)isVideoRotationAngleSupported:(CGFloat)angle {
    return angle == 90 || ((self.preview || [self.sink isKindOfClass:AppsimCameraStill.class]) &&
                           (angle == 0 || angle == 180 || angle == 270));
}
- (CGFloat)videoRotationAngle { return ((self.turns + 1) % 4) * 90; }
- (void)setAngle:(CGFloat)value legacy:(BOOL)legacy {
    if (![self isVideoRotationAngleSupported:value]) return;
    NSUInteger quadrant = (NSUInteger)value / 90;
    if ([self.sink isKindOfClass:AppsimCameraStill.class]) {
        // Legacy capture clients crop the landscape sensor image before
        // applying its orientation. Preserve the existing upright fast
        // path for clients explicitly requesting 90-degree portrait pixels.
        static const NSUInteger orientation[] = {1, 6, 3, 8};
        self.sensorOrientation = legacy || value != 90 ? orientation[quadrant] : 0;
    }
    if (value == self.videoRotationAngle) return;
    self.turns = (quadrant + 3) % 4;
    [self.preview updateProjection];
}
- (void)setVideoRotationAngle:(CGFloat)value { [self setAngle:value legacy:NO]; }
- (BOOL)isVideoOrientationSupported { return [self isVideoRotationAngleSupported:0]; }
- (AVCaptureVideoOrientation)videoOrientation {
    switch (self.turns) {
        case 1: return AVCaptureVideoOrientationLandscapeLeft;
        case 2: return AVCaptureVideoOrientationPortraitUpsideDown;
        case 3: return AVCaptureVideoOrientationLandscapeRight;
        default: return AVCaptureVideoOrientationPortrait;
    }
}
- (void)setVideoOrientation:(AVCaptureVideoOrientation)value {
    switch (value) {
        case AVCaptureVideoOrientationPortrait: [self setAngle:90 legacy:YES]; break;
        case AVCaptureVideoOrientationLandscapeLeft: [self setAngle:180 legacy:YES]; break;
        case AVCaptureVideoOrientationPortraitUpsideDown: [self setAngle:270 legacy:YES]; break;
        case AVCaptureVideoOrientationLandscapeRight: [self setAngle:0 legacy:YES]; break;
    }
}
- (BOOL)isVideoStabilizationSupported { return NO; }
- (AVCaptureVideoStabilizationMode)preferredVideoStabilizationMode { return AVCaptureVideoStabilizationModeOff; }
- (void)setPreferredVideoStabilizationMode:(AVCaptureVideoStabilizationMode)mode {}
- (AVCaptureVideoStabilizationMode)activeVideoStabilizationMode { return AVCaptureVideoStabilizationModeOff; }
- (BOOL)isVideoMirroringSupported { return self.preview != nil; }
- (BOOL)isVideoMirrored {
    return self.followsLens ? self.owner.committedPosition == AVCaptureDevicePositionFront : self.mirror;
}
- (void)setVideoMirrored:(BOOL)value {
    if (!self.preview) return;
    self.followsLens = NO;
    self.mirror = value;
    [self.preview updateProjection];
}
- (BOOL)automaticallyAdjustsVideoMirroring { return self.followsLens; }
- (void)setAutomaticallyAdjustsVideoMirroring:(BOOL)value {
    if (!self.preview || value == self.followsLens) return;
    if (!value) self.mirror = self.videoMirrored;
    self.followsLens = value;
    [self.preview updateProjection];
}
@end

// Capture graph objects are never connected to an AVFoundation media server.
// Check both generations at the eventual delivery point. In particular a
// suspended delegate queue must not replay a frame from a previous lens.
static BOOL valid(AppsimCameraSession *session, NSUInteger generation, NSUInteger revision) {
    if (!authorized() || appsim_camera_source_revision() != revision) return NO;
    @synchronized (graph) {
        return session && session == active && session.started && !session.paused && !session.depth &&
            session.input && session.generation == generation;
    }
}

static void notifyCamera(AppsimCameraSession *session, NSNotificationName event, NSDictionary *info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:event object:session userInfo:info];
    });
}

static void runtimeError(AppsimCameraSession *session, AVError reason) {
    notifyCamera(session, AVCaptureSessionRuntimeErrorNotification, @{AVCaptureSessionErrorKey:cameraError(reason)});
}

@implementation AppsimCameraStill
CAMERA_CONNECTION
- (NSArray *)availablePhotoCodecTypes { return @[AVVideoCodecTypeJPEG]; }
- (NSArray *)availablePhotoFileTypes { return @[AVFileTypeJPEG]; }
- (NSArray *)availablePhotoPixelFormatTypes { return @[]; }
- (NSArray *)availableRawPhotoPixelFormatTypes { return @[]; }
- (NSArray *)availableRawPhotoFileTypes { return @[]; }
- (NSArray *)availableRawPhotoCodecTypes { return @[]; }
- (NSArray *)supportedPhotoCodecTypesForFileType:(AVFileType)type {
    return [type isEqual:AVFileTypeJPEG] ? self.availablePhotoCodecTypes : @[];
}
- (NSArray *)supportedPhotoPixelFormatTypesForFileType:(AVFileType)type { return @[]; }
- (NSArray *)supportedRawPhotoPixelFormatTypesForFileType:(AVFileType)type { return @[]; }
- (BOOL)isAppleProRAWSupported { return NO; }
- (BOOL)isLivePhotoCaptureSupported { return NO; }
- (BOOL)isDepthDataDeliverySupported { return NO; }
- (AVCapturePhotoQualityPrioritization)maxPhotoQualityPrioritization {
    return AVCapturePhotoQualityPrioritizationBalanced;
}
- (void)setMaxPhotoQualityPrioritization:(AVCapturePhotoQualityPrioritization)value {}
- (NSArray *)supportedRawPhotoCodecTypesForRawPhotoPixelFormatType:(OSType)format fileType:(AVFileType)type {
    return @[];
}
- (NSArray *)preparedPhotoSettingsArray { return @[]; }
- (void)setPreparedPhotoSettingsArray:(NSArray *)settings
                    completionHandler:(void (^)(BOOL prepared, NSError *error))handler {
    if (handler) dispatch_async(photoQueue, ^{ handler(YES, nil); });
}
- (AVCapturePhotoSettings *)photoSettingsForSceneMonitoring { return nil; }
- (void)setPhotoSettingsForSceneMonitoring:(AVCapturePhotoSettings *)value {}
- (NSUInteger)maxBracketedCapturePhotoCount { return 0; }
- (NSArray *)availableLivePhotoVideoCodecTypes { return @[]; }
- (NSArray *)availableSemanticSegmentationMatteTypes { return @[]; }
- (NSArray *)enabledSemanticSegmentationMatteTypes { return @[]; }
- (void)setEnabledSemanticSegmentationMatteTypes:(NSArray *)value {}
- (BOOL)isAutoDeferredPhotoDeliverySupported { return NO; }
- (BOOL)isStillImageStabilizationSupported { return NO; }
- (BOOL)isStillImageStabilizationScene { return NO; }
- (BOOL)isVirtualDeviceFusionSupported { return NO; }
- (BOOL)isDualCameraFusionSupported { return NO; }
- (BOOL)isVirtualDeviceConstituentPhotoDeliverySupported { return NO; }
- (BOOL)isDualCameraDualPhotoDeliverySupported { return NO; }
- (BOOL)isCameraCalibrationDataDeliverySupported { return NO; }
- (BOOL)isAutoRedEyeReductionSupported { return NO; }
- (BOOL)isFlashScene { return NO; }
- (BOOL)isLensStabilizationDuringBracketedCaptureSupported { return NO; }
- (BOOL)isContentAwareDistortionCorrectionSupported { return NO; }
- (BOOL)isZeroShutterLagSupported { return NO; }
- (BOOL)isResponsiveCaptureSupported { return NO; }
- (BOOL)isConstantColorSupported { return NO; }
- (BOOL)isShutterSoundSuppressionSupported { return NO; }
- (BOOL)isCameraSensorOrientationCompensationSupported { return NO; }
- (BOOL)isPortraitEffectsMatteDeliverySupported { return NO; }
CAMERA_OFF(isFastCapturePrioritizationSupported, setFastCapturePrioritizationSupported)
CAMERA_OFF(isFastCapturePrioritizationEnabled, setFastCapturePrioritizationEnabled)
CAMERA_OFF(isAppleProRAWEnabled, setAppleProRAWEnabled)
CAMERA_OFF(isAutoDeferredPhotoDeliveryEnabled, setAutoDeferredPhotoDeliveryEnabled)
CAMERA_OFF(isVirtualDeviceConstituentPhotoDeliveryEnabled, setVirtualDeviceConstituentPhotoDeliveryEnabled)
CAMERA_OFF(isDualCameraDualPhotoDeliveryEnabled, setDualCameraDualPhotoDeliveryEnabled)
CAMERA_OFF(isLivePhotoCaptureEnabled, setLivePhotoCaptureEnabled)
CAMERA_OFF(isLivePhotoCaptureSuspended, setLivePhotoCaptureSuspended)
CAMERA_OFF(preservesLivePhotoCaptureSuspendedOnSessionStop, setPreservesLivePhotoCaptureSuspendedOnSessionStop)
CAMERA_OFF(isLivePhotoAutoTrimmingEnabled, setLivePhotoAutoTrimmingEnabled)
CAMERA_OFF(isContentAwareDistortionCorrectionEnabled, setContentAwareDistortionCorrectionEnabled)
CAMERA_OFF(isZeroShutterLagEnabled, setZeroShutterLagEnabled)
CAMERA_OFF(isResponsiveCaptureEnabled, setResponsiveCaptureEnabled)
CAMERA_OFF(isConstantColorEnabled, setConstantColorEnabled)
CAMERA_OFF(isCameraSensorOrientationCompensationEnabled, setCameraSensorOrientationCompensationEnabled)
CAMERA_OFF(isDepthDataDeliveryEnabled, setDepthDataDeliveryEnabled)
CAMERA_OFF(isPortraitEffectsMatteDeliveryEnabled, setPortraitEffectsMatteDeliveryEnabled)
- (NSArray *)supportedFlashModes { return @[@(AVCaptureFlashModeOff)]; }
- (CMVideoDimensions)maxPhotoDimensions { return dimensions; }
- (void)setMaxPhotoDimensions:(CMVideoDimensions)value {}
- (BOOL)isHighResolutionCaptureEnabled { return NO; }
- (void)setHighResolutionCaptureEnabled:(BOOL)value {}
- (void)capturePhotoWithSettings:(AVCapturePhotoSettings *)settings
                        delegate:(id<AVCapturePhotoCaptureDelegate>)delegate {
    if (!delegate) return;
    AppsimCameraSession *session;
    NSUInteger generation;
    BOOL front, reserved;
    @synchronized (graph) {
        session = self.link.owner;
        generation = session.generation;
        front = session.input.device.position == AVCaptureDevicePositionFront;
        reserved = outstandingPhotos < 3;
        if (reserved) ++outstandingPhotos;
    }
    NSUInteger revision = appsim_camera_source_revision();
    BOOL local = [settings isKindOfClass:AppsimCameraSettings.class];
    BOOL supported = local && !((AppsimCameraSettings *)settings).unsupported;
    AppsimCameraResolved *resolved = class_createInstance(AppsimCameraResolved.class, 0);
    resolved.identifier = local ? settings.uniqueID : 0;
    resolved.sensorOrientation = self.link.sensorOrientation;
    AppsimCameraPhoto *photo = class_createInstance(AppsimCameraPhoto.class, 0);
    photo.settings = resolved;
    photo.stamp = captureTime();
    void (^complete)(NSError *) = ^(NSError *error) {
        if ([delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)])
            [delegate captureOutput:self didFinishProcessingPhoto:photo error:error];
        if ([delegate respondsToSelector:@selector(captureOutput:didFinishCaptureForResolvedSettings:error:)])
            [delegate captureOutput:self didFinishCaptureForResolvedSettings:resolved error:error];
    };
    if (!reserved) {
        complete(cameraError(AVErrorMaximumStillImageCaptureRequestsExceeded));
        return;
    }
    dispatch_async(photoQueue, ^{ @autoreleasepool {
        NSError *error = nil;
        if (!authorized()) error = cameraError(AVErrorApplicationIsNotAuthorizedToUseDevice);
        else if (!supported) error = cameraError(AVErrorInvalidSourceMedia);
        else if (!self.link.enabled || !valid(session, generation, revision))
            error = cameraError(AVErrorSessionNotRunning);
        if (!error) {
            if ([delegate respondsToSelector:@selector(captureOutput:willBeginCaptureForResolvedSettings:)])
                [delegate captureOutput:self willBeginCaptureForResolvedSettings:resolved];
            if ([delegate respondsToSelector:@selector(captureOutput:willCapturePhotoForResolvedSettings:)])
                [delegate captureOutput:self willCapturePhotoForResolvedSettings:resolved];
            CGImageRef pixels = resolved.sensorOrientation ? appsim_camera_sensor_image(front) :
                                                            appsim_camera_source_image(front);
            id image = CFBridgingRelease(pixels);
            NSData *jpeg = resolved.sensorOrientation ?
                appsim_camera_encode_jpeg((__bridge CGImageRef)image, resolved.sensorOrientation) :
                appsim_camera_source_jpeg(front);
            if ([delegate respondsToSelector:@selector(captureOutput:didCapturePhotoForResolvedSettings:)])
                [delegate captureOutput:self didCapturePhotoForResolvedSettings:resolved];
            @synchronized (graph) {
                if (!jpeg.length || !image) error = cameraError(AVErrorNoDataCaptured);
                else if (!self.link.enabled || !valid(session, generation, revision))
                    error = cameraError(AVErrorSessionConfigurationChanged);
                else {
                    photo.data = jpeg;
                    photo.image = image;
                    ++photos;
                }
            }
        }
        @synchronized (graph) { --outstandingPhotos; }
        complete(error);
    }});
}
@end

// Work in the unrotated picture's coordinates for gravity and clipping. The
// same final transform maps normalized portrait metadata to preview points.
typedef struct {
    CGRect viewport;
    CGPoint center;
    CGAffineTransform orientation;
    CGAffineTransform projection;
    __unsafe_unretained CALayerContentsGravity gravity;
} CameraLayout;

static CameraLayout previewLayout(AppsimCameraPreview *preview) {
    CGRect bounds = preview.bounds;
    AppsimCameraConnection *connection = preview.link;
    NSUInteger turns = connection.turns;
    CGFloat sign = connection.videoMirrored ? -1 : 1;
    CameraLayout layout = {0};
    layout.center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    layout.viewport.size = turns % 2 ? CGSizeMake(bounds.size.height, bounds.size.width) : bounds.size;
    switch (turns) {
        case 1: layout.orientation = CGAffineTransformMake(0, 1, -sign, 0, 0, 0); break;
        case 2: layout.orientation = CGAffineTransformMake(-sign, 0, 0, -1, 0, 0); break;
        case 3: layout.orientation = CGAffineTransformMake(0, -1, sign, 0, 0, 0); break;
        default: layout.orientation = CGAffineTransformMake(sign, 0, 0, 1, 0, 0); break;
    }
    CGFloat w = layout.viewport.size.width, h = layout.viewport.size.height;
    AVLayerVideoGravity gravity = preview.videoGravity;
    if ([gravity isEqual:AVLayerVideoGravityResize]) {
        layout.gravity = kCAGravityResize;
    } else {
        BOOL fill = [gravity isEqual:AVLayerVideoGravityResizeAspectFill];
        layout.gravity = fill ? kCAGravityResizeAspectFill : kCAGravityResizeAspect;
        CGFloat x = w / dimensions.width, y = h / dimensions.height;
        CGFloat scale = fill ? MAX(x, y) : MIN(x, y);
        w = scale * dimensions.width;
        h = scale * dimensions.height;
    }
    CGAffineTransform t = layout.orientation;
    layout.projection = CGAffineTransformMake(t.a * w, t.b * w, t.c * h, t.d * h,
        layout.center.x - (t.a * w + t.c * h) / 2, layout.center.y - (t.b * w + t.d * h) / 2);
    return layout;
}

@implementation AppsimCameraPreview
- (instancetype)initWithSession:(AVCaptureSession *)session {
    // AVCaptureVideoPreviewLayer.init delegates to initWithSession:nil on
    // Catalyst. Enter the superclass implementation directly, keeping its
    // media graph empty even when the client supplies a synthetic session.
    AVCaptureSession *empty = nil;
    if ((self = [super initWithSession:empty])) self.session = session;
    return self;
}
- (instancetype)initWithSessionWithNoConnection:(AVCaptureSession *)session {
    AVCaptureSession *empty = nil;
    if ((self = [super initWithSessionWithNoConnection:empty])) self.session = session;
    return self;
}
- (AVCaptureSession *)session { return self.owner; }
- (void)setSessionWithNoConnection:(AVCaptureSession *)session { self.session = session; }
- (void)setSession:(AVCaptureSession *)value {
    AppsimCameraSession *next = [value isKindOfClass:AppsimCameraSession.class] ? (id)value : nil;
    @synchronized (graph) {
        if (next == self.owner) return;
        [self.owner.previews removeObject:self];
        self.link.owner = nil;
        self.link.preview = nil;
        self.owner = next;
        AppsimCameraConnection *connection = next ? class_createInstance(AppsimCameraConnection.class, 0) : nil;
        connection.owner = next;
        connection.preview = self;
        self.link = connection;
        [next.previews addObject:self];
        next.renderedGeneration = 0;
        [self clearBinding];
    }
}
// Called under the graph lock. A new binding or a frame delivered before the
// main queue drains this block invalidates the old request to blank the layer.
- (void)clearBinding {
    NSUInteger version = self.displayVersion + 1;
    self.displayVersion = version;
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (graph) { if (self.displayVersion != version) return; }
        [self show:nil];
    });
}
- (AVCaptureConnection *)connection { return self.link; }
- (BOOL)isPreviewing { return self.picture.contents && self.link.active; }
- (AVLayerVideoGravity)videoGravity { return self.gravity ?: AVLayerVideoGravityResizeAspect; }
- (void)setVideoGravity:(AVLayerVideoGravity)value {
    self.gravity = value;
    [self updateProjection];
}
- (void)updateProjection {
    if (NSThread.isMainThread) [self setNeedsLayout];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self setNeedsLayout]; });
}
- (void)layoutSublayers {
    [super layoutSublayers];
    CALayer *picture = self.picture;
    if (!picture) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CameraLayout layout = previewLayout(self);
    picture.bounds = layout.viewport;
    picture.position = layout.center;
    picture.affineTransform = layout.orientation;
    picture.contentsGravity = layout.gravity;
    [CATransaction commit];
}
- (void)show:(id)image {
    if (!self.picture && image) {
        self.picture = [CALayer layer];
        self.picture.masksToBounds = YES;
        self.picture.backgroundColor = UIColor.blackColor.CGColor;
        [self insertSublayer:self.picture atIndex:0];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.picture.contents = image;
    [self setNeedsLayout];
    [CATransaction commit];
}
- (CGPoint)captureDevicePointOfInterestForPoint:(CGPoint)point {
    if (CGRectIsEmpty(self.bounds)) return CGPointZero;
    return CGPointApplyAffineTransform(point, CGAffineTransformInvert(previewLayout(self).projection));
}
- (CGPoint)pointForCaptureDevicePointOfInterest:(CGPoint)point {
    if (CGRectIsEmpty(self.bounds)) return CGPointZero;
    return CGPointApplyAffineTransform(point, previewLayout(self).projection);
}
- (CGRect)rectForMetadataOutputRectOfInterest:(CGRect)rect {
    if (CGRectIsEmpty(self.bounds)) return CGRectZero;
    return CGRectApplyAffineTransform(rect, previewLayout(self).projection);
}
- (CGRect)metadataOutputRectOfInterestForRect:(CGRect)rect {
    if (CGRectIsEmpty(self.bounds)) return CGRectZero;
    return CGRectApplyAffineTransform(rect, CGAffineTransformInvert(previewLayout(self).projection));
}
- (AVMetadataObject *)transformedMetadataObjectForMetadataObject:(AVMetadataObject *)object {
    if (CGRectIsEmpty(self.bounds) || ![object isKindOfClass:AppsimCameraCode.class]) return nil;
    AppsimCameraCode *result = class_createInstance(AppsimCameraCode.class, 0);
    result.payload = ((AppsimCameraCode *)object).payload;
    result.stamp = object.time;
    result.region = ((AppsimCameraCode *)object).region;
    result.projection = previewLayout(self).projection;
    return result;
}
@end

static void enqueueVideo(AppsimCameraSession *session, AppsimCameraVideo *output, BOOL front,
                         NSUInteger generation, NSUInteger revision) {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> receiver;
    dispatch_queue_t queue;
    NSUInteger subscription;
    AppsimCameraConnection *link;
    @synchronized (graph) {
        link = output.link;
        receiver = output.receiver;
        queue = output.queue;
        if (!queue || !receiver || !link.enabled || output.pending) return;
        output.pending = YES;
        subscription = output.subscription;
    }
    id sample = CFBridgingRelease(appsim_camera_source_sample(front, captureTime()));
    if (!sample) {
        @synchronized (graph) { if (output.subscription == subscription) output.pending = NO; }
        return;
    }
    // A suspended app queue may outlive the entire view. A queued callback
    // must not keep the old graph, its receiver or the queue itself alive.
    __weak AppsimCameraSession *weakSession = session;
    __weak AppsimCameraVideo *weakOutput = output;
    __weak id<AVCaptureVideoDataOutputSampleBufferDelegate> weakReceiver = receiver;
    dispatch_async(queue, ^{ @autoreleasepool {
        AppsimCameraVideo *sink = weakOutput;
        id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate = weakReceiver;
        if (sink.receiver == delegate && sink.subscription == subscription && sink.link == link &&
            link.enabled && valid(weakSession, generation, revision) &&
            [delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
            [delegate captureOutput:sink didOutputSampleBuffer:(__bridge CMSampleBufferRef)sample fromConnection:link];
        }
        @synchronized (graph) { if (sink.subscription == subscription) sink.pending = NO; }
    }});
}

static void enqueueCode(AppsimCameraSession *session, AppsimCameraMetadata *output, BOOL front,
                        NSUInteger generation, NSUInteger revision) {
    CGRect codeRect;
    NSString *payload = appsim_camera_source_code(front, revision, &codeRect);
    if (!payload.length) return;
    id<AVCaptureMetadataOutputObjectsDelegate> receiver;
    dispatch_queue_t queue;
    NSUInteger subscription;
    AppsimCameraConnection *link;
    @synchronized (graph) {
        link = output.link;
        receiver = output.receiver;
        queue = output.queue;
        if (!queue || !receiver || !link.enabled || output.pending || scannedRevision == revision ||
            !output.types.count || CGRectIsEmpty(CGRectIntersection(codeRect, output.region))) return;
        output.pending = YES;
        subscription = output.subscription;
    }
    __weak AppsimCameraSession *weakSession = session;
    __weak AppsimCameraMetadata *weakOutput = output;
    __weak id<AVCaptureMetadataOutputObjectsDelegate> weakReceiver = receiver;
    dispatch_async(queue, ^{ @autoreleasepool {
        AppsimCameraMetadata *sink = weakOutput;
        id<AVCaptureMetadataOutputObjectsDelegate> delegate = weakReceiver;
        BOOL send = NO;
        if ([delegate respondsToSelector:@selector(captureOutput:didOutputMetadataObjects:fromConnection:)]) {
            @synchronized (graph) {
                if (sink.receiver == delegate && sink.subscription == subscription && sink.link == link &&
                    sink.types.count && link.enabled && scannedRevision != revision &&
                    !CGRectIsEmpty(CGRectIntersection(codeRect, sink.region)) &&
                    valid(weakSession, generation, revision)) {
                    scannedRevision = revision;
                    ++scans;
                    send = YES;
                }
            }
        }
        if (send) {
            AppsimCameraCode *code = class_createInstance(AppsimCameraCode.class, 0);
            code.payload = payload;
            code.region = codeRect;
            code.projection = CGAffineTransformIdentity;
            code.stamp = captureTime();
            [delegate captureOutput:sink didOutputMetadataObjects:@[code] fromConnection:link];
        }
        @synchronized (graph) { if (sink.subscription == subscription) sink.pending = NO; }
    }});
}

// Called under the graph lock. A timer is shared across lens and session
// changes. It never keeps an otherwise unreachable session alive.
static void startClock(void) {
    if (clockSource) return;
    clockSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, producer);
    dispatch_source_set_timer(clockSource, DISPATCH_TIME_NOW, NSEC_PER_SEC / 10, NSEC_PER_MSEC * 10);
    dispatch_source_set_event_handler(clockSource, ^{ @autoreleasepool {
        AppsimCameraSession *session;
        @synchronized (graph) {
            session = active;
            if (!session) {
                dispatch_source_cancel(clockSource);
                clockSource = nil;
            }
        }
        [session produce];
    }});
    dispatch_resume(clockSource);
}

static void notifyInterruption(AppsimCameraSession *session) {
    notifyCamera(session, AVCaptureSessionWasInterruptedNotification,
                 @{AVCaptureSessionInterruptionReasonKey:
                       @(AVCaptureSessionInterruptionReasonVideoDeviceNotAvailableInBackground)});
}

static void transition(BOOL suspended) {
    AppsimCameraSession *session;
    @synchronized (graph) {
        background = suspended;
        session = active;
        if (!session || session.paused == suspended) return;
        session.paused = suspended;
        session.generation++;
    }
    if (suspended) {
        [session clearPreviews];
        notifyInterruption(session);
    } else {
        notifyCamera(session, AVCaptureSessionInterruptionEndedNotification, nil);
    }
}

@implementation AppsimCameraSession
- (BOOL)isRunning { return self.started; }
- (BOOL)isInterrupted { return self.paused; }
- (BOOL)canSetSessionPreset:(AVCaptureSessionPreset)preset { return preset.length > 0; }
- (AVCaptureSessionPreset)sessionPreset { return self.preset ?: AVCaptureSessionPresetHigh; }
- (void)setSessionPreset:(AVCaptureSessionPreset)preset { self.preset = preset; }
- (void)setAutomaticallyConfiguresApplicationAudioSession:(BOOL)value {}
- (BOOL)automaticallyConfiguresApplicationAudioSession { return NO; }
- (void)setUsesApplicationAudioSession:(BOOL)value {}
- (BOOL)usesApplicationAudioSession { return NO; }
- (void)beginConfiguration { @synchronized (graph) { self.depth++; self.generation++; } }
- (void)commitConfiguration {
    @synchronized (graph) {
        if (!self.depth) return;
        self.depth--;
        self.generation++;
        if (!self.depth) {
            self.committedPosition = self.input.device.position;
            if (!self.input) [self clearPreviews];
        }
    }
}
- (NSArray *)inputs { id input = self.input; return input ? @[input] : @[]; }
- (NSArray *)outputs { @synchronized (graph) { return [self.sinks copy]; } }
- (NSArray *)connections {
    @synchronized (graph) {
        NSMutableArray *result = [NSMutableArray new];
        for (id<AppsimCameraSink> sink in self.sinks) if (sink.link) [result addObject:sink.link];
        for (AppsimCameraPreview *layer in self.previews) if (layer.link) [result addObject:layer.link];
        return [result copy];
    }
}
- (BOOL)canAddInput:(AVCaptureInput *)input {
    @synchronized (graph) {
        return [input isKindOfClass:AppsimCameraInput.class] && !self.input &&
            !((AppsimCameraInput *)input).owner && ((AppsimCameraInput *)input).camera;
    }
}
- (void)addInput:(AVCaptureInput *)input {
    @synchronized (graph) {
        if (![self canAddInput:input]) return;
        self.input = (AppsimCameraInput *)input;
        self.input.owner = self;
        if (!self.depth) self.committedPosition = self.input.device.position;
        self.generation++;
    }
}
- (void)removeInput:(AVCaptureInput *)input {
    @synchronized (graph) {
        if (self.input != input) return;
        self.input.owner = nil;
        self.input = nil;
        self.generation++;
        // The previous picture and lens remain visible until an outermost
        // commit either removes the input or starts rendering the new lens.
        if (!self.depth) {
            self.committedPosition = AVCaptureDevicePositionUnspecified;
            [self clearPreviews];
        }
    }
}
- (BOOL)canAddOutput:(AVCaptureOutput *)output {
    @synchronized (graph) {
        if (![output isKindOfClass:AppsimCameraStill.class] &&
            ![output isKindOfClass:AppsimCameraVideo.class] &&
            ![output isKindOfClass:AppsimCameraMetadata.class]) return NO;
        if (((id<AppsimCameraSink>)output).link.owner) return NO;
        for (id sink in self.sinks) if ([sink class] == [output class]) return NO;
        return self.sinks.count < 3;
    }
}
- (void)addOutput:(AVCaptureOutput *)output {
    @synchronized (graph) {
        if (![self canAddOutput:output]) return;
        AppsimCameraConnection *link = class_createInstance(AppsimCameraConnection.class, 0);
        link.owner = self;
        link.sink = output;
        ((id<AppsimCameraSink>)output).link = link;
        [self.sinks addObject:(id)output];
        self.generation++;
    }
}
- (void)removeOutput:(AVCaptureOutput *)output {
    @synchronized (graph) {
        NSUInteger index = [self.sinks indexOfObjectIdenticalTo:(id)output];
        if (index == NSNotFound) return;
        id<AppsimCameraSink> sink = (id)output;
        sink.link.owner = nil;
        sink.link = nil;
        [self.sinks removeObjectAtIndex:index];
        self.generation++;
    }
}
- (void)startRunning {
    if (!authorized()) {
        runtimeError(self, AVErrorApplicationIsNotAuthorizedToUseDevice);
        return;
    }
    BOOL paused;
    @synchronized (graph) {
        if (self.started) return;
        if (active && active != self) {
            runtimeError(self, AVErrorDeviceAlreadyUsedByAnotherSession);
            return;
        }
        if (!self.input || self.depth) {
            runtimeError(self, AVErrorDeviceNotConnected);
            return;
        }
        active = self;
        self.started = YES;
        paused = background;
        self.paused = paused;
        self.generation++;
        startClock();
    }
    notifyCamera(self, AVCaptureSessionDidStartRunningNotification, nil);
    if (paused) notifyInterruption(self);
}
- (void)stopRunning {
    @synchronized (graph) {
        if (!self.started) return;
        self.started = NO;
        self.paused = NO;
        self.generation++;
        if (active == self) active = nil;
    }
    [self clearPreviews];
    notifyCamera(self, AVCaptureSessionDidStopRunningNotification, nil);
}
- (void)clearPreviews {
    @synchronized (graph) {
        if (self.started && !self.paused && (self.depth || self.input)) return;
        self.renderedGeneration = 0;
        for (AppsimCameraPreview *layer in self.previews.allObjects) [layer clearBinding];
    }
}
- (void)produce {
    if (!authorized()) {
        [self stopRunning];
        runtimeError(self, AVErrorApplicationIsNotAuthorizedToUseDevice);
        return;
    }
    BOOL front, preview;
    NSUInteger generation, revision = appsim_camera_source_revision();
    AppsimCameraVideo *video = nil;
    AppsimCameraMetadata *metadata = nil;
    @synchronized (graph) {
        if (!self.started || self.paused || self.depth || !self.input) return;
        front = self.input.device.position == AVCaptureDevicePositionFront;
        generation = self.generation;
        preview = !self.previewPending && self.previews.count &&
            (self.renderedGeneration != generation || self.renderedRevision != revision);
        for (id sink in self.sinks) {
            if ([sink isKindOfClass:AppsimCameraVideo.class]) video = sink;
            if ([sink isKindOfClass:AppsimCameraMetadata.class] && scannedRevision != revision) metadata = sink;
        }
    }
    id image = CFBridgingRelease(appsim_camera_source_image(front));
    @synchronized (graph) {
        if (!valid(self, generation, revision)) return;
        if (!image) {
            [self stopRunning];
            runtimeError(self, AVErrorNoDataCaptured);
            return;
        }
        ++frames;
        if (preview) self.previewPending = YES;
    }
    if (preview) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *layers = nil;
            @synchronized (graph) {
                self.previewPending = NO;
                if (valid(self, generation, revision)) {
                    layers = self.previews.allObjects;
                    self.renderedGeneration = generation;
                    self.renderedRevision = revision;
                }
            }
            for (AppsimCameraPreview *layer in layers) {
                BOOL enabled;
                @synchronized (graph) {
                    if (layer.owner != self || !valid(self, generation, revision)) continue;
                    layer.displayVersion++;
                    enabled = layer.link.enabled;
                }
                [layer show:enabled ? image : nil];
            }
        });
    }
    if (video) enqueueVideo(self, video, front, generation, revision);
    if (metadata) enqueueCode(self, metadata, front, generation, revision);
}
@end

// Keep factory signatures visible to Clang. Only selectors explicitly listed
// below are installed. Authorization continues to use the permission adapter.
@interface AppsimCameraFactories : NSObject
@end
@implementation AppsimCameraFactories
+ (NSArray *)devices { return devices(nil, nil, AVCaptureDevicePositionUnspecified); }
+ (NSArray *)devicesWithMediaType:(AVMediaType)media {
    return devices(nil, media, AVCaptureDevicePositionUnspecified);
}
+ (AVCaptureDevice *)defaultDeviceWithMediaType:(AVMediaType)media {
    return devices(nil, media, AVCaptureDevicePositionBack).firstObject;
}
+ (AVCaptureDevice *)defaultDeviceWithDeviceType:(AVCaptureDeviceType)type
                                       mediaType:(AVMediaType)media
                                        position:(AVCaptureDevicePosition)position {
    return type ? devices(@[type], media, position).firstObject : nil;
}
+ (AVCaptureDevice *)deviceWithUniqueID:(NSString *)identifier {
    for (AVCaptureDevice *device in devices(nil, nil, AVCaptureDevicePositionUnspecified))
        if ([device.uniqueID isEqual:identifier]) return device;
    return nil;
}
+ (AVCaptureDevice *)systemPreferredCamera { return devices(nil, nil, AVCaptureDevicePositionBack).firstObject; }
+ (AVCaptureDevice *)userPreferredCamera { return nil; }
+ (void)setUserPreferredCamera:(AVCaptureDevice *)camera {}
+ (AVCaptureDeviceDiscoverySession *)discoverySessionWithDeviceTypes:(NSArray *)types
                                                          mediaType:(AVMediaType)media
                                                           position:(AVCaptureDevicePosition)position {
    AppsimCameraDiscovery *result = class_createInstance(AppsimCameraDiscovery.class, 0);
    result.matches = devices(types ?: @[], media, position);
    return result;
}
+ (AVCaptureDeviceInput *)deviceInputWithDevice:(AVCaptureDevice *)device error:(NSError **)error {
    return [[AppsimCameraInput alloc] initWithDevice:device error:error];
}
+ (AVCapturePhotoSettings *)photoSettings { return photoSettings(nil); }
+ (AVCapturePhotoSettings *)photoSettingsWithFormat:(NSDictionary *)format { return photoSettings(format); }
+ (AVCapturePhotoSettings *)photoSettingsWithRawPixelFormatType:(OSType)raw {
    return photoSettings(@{});
}
+ (AVCapturePhotoSettings *)photoSettingsWithRawPixelFormatType:(OSType)raw
                                               processedFormat:(NSDictionary *)format {
    return raw ? photoSettings(@{}) : photoSettings(format);
}
+ (AVCapturePhotoSettings *)photoSettingsWithRawPixelFormatType:(OSType)raw
                                                   rawFileType:(AVFileType)rawFile
                                               processedFormat:(NSDictionary *)format
                                             processedFileType:(AVFileType)file {
    if (raw || rawFile || (file && ![file isEqual:AVFileTypeJPEG])) return photoSettings(@{});
    return photoSettings(format);
}
+ (AVCapturePhotoSettings *)photoSettingsFromPhotoSettings:(AVCapturePhotoSettings *)original {
    if (![original isKindOfClass:AppsimCameraSettings.class]) return photoSettings(@{});
    AppsimCameraSettings *result = photoSettings(original.format);
    result.priority = original.photoQualityPrioritization;
    return result;
}
+ (AVCaptureVideoPreviewLayer *)layerWithSession:(AVCaptureSession *)session {
    return [[AppsimCameraPreview alloc] initWithSession:session];
}
+ (AVCaptureVideoPreviewLayer *)layerWithSessionWithNoConnection:(AVCaptureSession *)session {
    return [[AppsimCameraPreview alloc] initWithSessionWithNoConnection:session];
}
@end

// Allocation retains the documented +1 convention, including the optimized
// alloc/init path used by Swift. A preview needs normal CALayer backing.
typedef id (*LayerAllocator)(Class, SEL, NSZone *) __attribute__((ns_returns_retained));
static LayerAllocator allocateLayer;
static char factoryKey;

static id allocateObject(Class receiver, SEL command, NSZone *zone) NS_RETURNS_RETAINED {
    Class type = objc_getAssociatedObject(receiver, &factoryKey) ?: receiver;
    if (type == AppsimCameraPreview.class) return allocateLayer(type, @selector(allocWithZone:), zone);
    if (type == AppsimCameraSettings.class) return photoSettings(nil);
    id result = class_createInstance(type, 0);
    if (type == AppsimCameraSession.class) {
        AppsimCameraSession *session = result;
        session.sinks = [NSMutableArray new];
        session.previews = [NSHashTable weakObjectsHashTable];
    } else if (type == AppsimCameraMetadata.class) {
        AppsimCameraMetadata *metadata = result;
        metadata.types = @[];
        metadata.region = CGRectMake(0, 0, 1, 1);
    } else if (type == AppsimCameraVideo.class) {
        ((AppsimCameraVideo *)result).discard = YES;
    }
    return result;
}

static id allocateDefault(Class receiver, SEL command) NS_RETURNS_RETAINED {
    return allocateObject(receiver, command, NULL);
}

static id newDefault(Class receiver, SEL command) NS_RETURNS_RETAINED {
    return [allocateObject(receiver, command, NULL) init];
}

static BOOL matchingSignatures(Method original, Method replacement) {
    if (!original || !replacement || !method_getImplementation(original) ||
        method_getNumberOfArguments(original) != method_getNumberOfArguments(replacement)) return NO;
    char first[128], second[128];
    for (unsigned i = 0; i <= method_getNumberOfArguments(original); ++i) {
        if (i == 0) {
            method_getReturnType(original, first, sizeof(first));
            method_getReturnType(replacement, second, sizeof(second));
        } else {
            method_getArgumentType(original, i - 1, first, sizeof(first));
            method_getArgumentType(replacement, i - 1, second, sizeof(second));
        }
        const char *actual = first + strspn(first, "rnNoORV");
        const char *expected = second + strspn(second, "rnNoORV");
        if (i == 1 && strchr("@#", actual[0]) && strchr("@#", expected[0])) continue;
        if (strcmp(actual, expected) && !(actual[0] == '@' && expected[0] == '@')) return NO;
    }
    return YES;
}

static void installMethod(Class target, SEL selector, IMP implementation) {
    Method original = class_getInstanceMethod(target, selector);
    class_replaceMethod(target, selector, implementation, method_getTypeEncoding(original));
}

static BOOL installCapture(void) {
    struct { Class type; SEL selector; BOOL optional; } factories[] = {
        {AVCaptureDevice.class, @selector(devices), YES},
        {AVCaptureDevice.class, @selector(devicesWithMediaType:), YES},
        {AVCaptureDevice.class, @selector(defaultDeviceWithMediaType:)},
        {AVCaptureDevice.class, @selector(defaultDeviceWithDeviceType:mediaType:position:)},
        {AVCaptureDevice.class, @selector(deviceWithUniqueID:), YES},
        {AVCaptureDevice.class, @selector(systemPreferredCamera), YES},
        {AVCaptureDevice.class, @selector(userPreferredCamera), YES},
        {AVCaptureDevice.class, @selector(setUserPreferredCamera:), YES},
        {AVCaptureDeviceDiscoverySession.class, @selector(discoverySessionWithDeviceTypes:mediaType:position:)},
        {AVCaptureDeviceInput.class, @selector(deviceInputWithDevice:error:)},
        {AVCapturePhotoSettings.class, @selector(photoSettings)},
        {AVCapturePhotoSettings.class, @selector(photoSettingsWithFormat:)},
        {AVCapturePhotoSettings.class, @selector(photoSettingsFromPhotoSettings:), YES},
        {AVCapturePhotoSettings.class, @selector(photoSettingsWithRawPixelFormatType:), YES},
        {AVCapturePhotoSettings.class, @selector(photoSettingsWithRawPixelFormatType:processedFormat:), YES},
        {AVCapturePhotoSettings.class,
         @selector(photoSettingsWithRawPixelFormatType:rawFileType:processedFormat:processedFileType:), YES},
        {AVCaptureVideoPreviewLayer.class, @selector(layerWithSession:)},
        {AVCaptureVideoPreviewLayer.class, @selector(layerWithSessionWithNoConnection:), YES},
    };
    struct { Class base, concrete; } allocations[] = {
        {AVCaptureSession.class, AppsimCameraSession.class},
        {AVCaptureDeviceInput.class, AppsimCameraInput.class},
        {AVCaptureDeviceRotationCoordinator.class, AppsimCameraRotation.class},
        {AVCaptureVideoDataOutput.class, AppsimCameraVideo.class},
        {AVCaptureMetadataOutput.class, AppsimCameraMetadata.class},
        {AVCapturePhotoOutput.class, AppsimCameraStill.class},
        {AVCapturePhotoSettings.class, AppsimCameraSettings.class},
        {AVCaptureVideoPreviewLayer.class, AppsimCameraPreview.class},
    };
    struct { SEL selector; IMP implementation; } constructors[] = {
        {@selector(alloc), (IMP)allocateDefault},
        {@selector(allocWithZone:), (IMP)allocateObject},
        {@selector(new), (IMP)newDefault},
    };
    Class synthetic[] = {
        AppsimCameraSession.class, AppsimCameraInput.class, AppsimCameraVideo.class,
        AppsimCameraMetadata.class, AppsimCameraStill.class, AppsimCameraDevice.class,
        AppsimCameraDiscovery.class, AppsimCameraConnection.class, AppsimCameraCode.class,
        AppsimCameraResolved.class, AppsimCameraPhoto.class, AppsimCameraFormat.class,
        AppsimCameraSettings.class, AppsimCameraRotation.class
    };
    // Verify each runtime signature before replacing any framework method.
    for (size_t i = 0; i < sizeof(factories)/sizeof(*factories); ++i) {
        Method original = class_getClassMethod(factories[i].type, factories[i].selector);
        if (!original && factories[i].optional) continue;
        if (!matchingSignatures(original,
                class_getClassMethod(AppsimCameraFactories.class, factories[i].selector))) return NO;
    }
    for (size_t i = 0; i < sizeof(allocations)/sizeof(*allocations); ++i) {
        if (!allocations[i].base || class_getSuperclass(allocations[i].concrete) != allocations[i].base)
            return NO;
        for (size_t j = 0; j < sizeof(constructors)/sizeof(*constructors); ++j) {
            SEL name = constructors[j].selector;
            if (!matchingSignatures(class_getClassMethod(allocations[i].base, name),
                                    class_getClassMethod(NSObject.class, name))) return NO;
        }
    }
    allocateLayer = (LayerAllocator)class_getMethodImplementation(object_getClass(CALayer.class),
                                                                 @selector(allocWithZone:));
    if (!allocateLayer) return NO;

    // These zero-initialized subclasses have no AV capture resources to tear
    // down. Use NSObject's lifecycle only on the synthetic subclasses. Its
    // normal destruction still runs the compiler-generated ARC destructors.
    SEL plain[] = {@selector(init), NSSelectorFromString(@"dealloc"),
                   @selector(description), @selector(debugDescription), @selector(hash), @selector(isEqual:)};
    for (size_t i = 0; i < sizeof(synthetic)/sizeof(*synthetic); ++i) {
        for (size_t j = 0; j < sizeof(plain)/sizeof(*plain); ++j) {
            Method method = class_getInstanceMethod(NSObject.class, plain[j]);
            if (!method || !class_addMethod(synthetic[i], plain[j], method_getImplementation(method),
                                           method_getTypeEncoding(method))) return NO;
        }
    }
    for (size_t i = 0; i < sizeof(allocations)/sizeof(*allocations); ++i) {
        Class base = allocations[i].base;
        objc_setAssociatedObject(base, &factoryKey, allocations[i].concrete, OBJC_ASSOCIATION_ASSIGN);
        for (size_t j = 0; j < sizeof(constructors)/sizeof(*constructors); ++j)
            installMethod(object_getClass(base), constructors[j].selector, constructors[j].implementation);
    }
    for (size_t i = 0; i < sizeof(factories)/sizeof(*factories); ++i) {
        SEL name = factories[i].selector;
        Class type = factories[i].type;
        if (!class_getClassMethod(type, name)) continue;
        installMethod(object_getClass(type), name, method_getImplementation(
            class_getClassMethod(AppsimCameraFactories.class, name)));
    }
    return YES;
}

BOOL appsim_camera_session_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        graph = [NSObject new];
        producer = dispatch_queue_create("appsim.camera.frames", DISPATCH_QUEUE_SERIAL);
        photoQueue = dispatch_queue_create("appsim.camera.photos", DISPATCH_QUEUE_SERIAL);
        coordinators = [NSHashTable weakObjectsHashTable];
        updateHorizon();
        installed = installCapture();
        if (!installed) return;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIDeviceOrientationDidChangeNotification object:nil queue:nil
                        usingBlock:^(NSNotification *note) {
            if (NSThread.isMainThread) updateHorizon();
            else dispatch_async(dispatch_get_main_queue(), ^{ updateHorizon(); });
        }];
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                        usingBlock:^(NSNotification *note) { transition(YES); }];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                        usingBlock:^(NSNotification *note) { transition(NO); }];
    });
    return installed;
}

NSDictionary *appsim_camera_session_status(void) {
    BOOL granted = installed && authorized();
    @synchronized (graph) {
        AppsimCameraSession *session = active;
        AVCaptureDevicePosition position = session.committedPosition;
        NSString *name = position == AVCaptureDevicePositionFront ? @"front" :
                         position == AVCaptureDevicePositionBack ? @"back" : @"none";
        return @{@"available":@(installed), @"authorized":@(granted), @"position":name,
                 @"running":@(session.started), @"interrupted":@(session.paused),
                 @"frames":@(frames), @"photos":@(photos), @"scans":@(scans)};
    }
}
