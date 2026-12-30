#pragma once

#import <Foundation/Foundation.h>

// Call once before UIApplicationMain, only for an explicitly opted-in
// process. Failure means this process cannot provide synthetic capture.
// Preview connections accept 0/90/180/270 degrees and optional horizontal
// mirroring. They default to 90 degrees (upright) and no mirroring. The app
// can observe horizon angles and apply them independently to the preview
// and still connections. Stills can use sensor pixels with EXIF rotation.
// Video samples and normalized metadata remain in portrait coordinates.
FOUNDATION_EXPORT BOOL appsim_camera_session_install(void);

// This snapshot never contains pixels, codes, app identifiers or file paths.
FOUNDATION_EXPORT NSDictionary *_Nonnull appsim_camera_session_status(void);
