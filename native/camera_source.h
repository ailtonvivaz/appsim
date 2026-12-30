#pragma once

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

enum { AppsimCameraWidth = 720, AppsimCameraHeight = 1280, AppsimCameraQRLimit = 256 };

/// Process-local, initially V1 with no code. Accept V1 or V2 and an optional
/// literal of 1...256 UTF-8 bytes. Each accepted command advances the revision,
/// including a repeat that rearms QR delivery. No rendering occurs in set.
BOOL appsim_camera_source_set(NSInteger version, NSString * _Nullable qr);
// Prepare on the serial worker. Publish only after UI dispatch admission.
typedef BOOL (^AppsimCameraCommit)(void);
AppsimCameraCommit _Nullable appsim_camera_prepare(NSData * _Nullable png);
NSInteger appsim_camera_source_version(void);
NSUInteger appsim_camera_source_revision(void);
NSString * _Nullable appsim_camera_source_qr(void);

/// Producer only. Return the code and its normalized top-left-origin bounds
/// from a single matching plate, excluding the white card and quiet zone.
NSString * _Nullable appsim_camera_source_code(BOOL front, NSUInteger revision, CGRect *bounds);

/// The default outputs are upright portrait images of the same synthetic target.
/// Each call snapshots one revision. Check the revision around a group of
/// calls if they must agree across a concurrent configuration change.
CGImageRef _Nullable appsim_camera_source_image(BOOL front) CF_RETURNS_RETAINED;
NSData * _Nullable appsim_camera_source_jpeg(BOOL front);

/// Still outputs that use EXIF orientation crop in landscape sensor coordinates.
CGImageRef _Nullable appsim_camera_sensor_image(BOOL front) CF_RETURNS_RETAINED;
NSData * _Nullable appsim_camera_encode_jpeg(CGImageRef _Nullable image, NSUInteger orientation);

/// Independent 32BGRA buffers. Drop the frame on allocation failure or if
/// the consumer already holds every buffer in the bounded pool.
CVPixelBufferRef _Nullable appsim_camera_source_frame(BOOL front) CF_RETURNS_RETAINED;
CMSampleBufferRef _Nullable appsim_camera_source_sample(BOOL front, CMTime timestamp)
    CF_RETURNS_RETAINED;

NS_ASSUME_NONNULL_END
