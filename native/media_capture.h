#pragma once

#import <IOSurface/IOSurfaceRef.h>
#import <UIKit/UIKit.h>

/// Capture the app's own windows on the main queue. No files are created.
UIImage * _Nullable shot_image(double scale);

/// The serial video queue owns the subscription. The caller closes the socket.
void stream_serve(int fd, int fps, int bitrate, double scale);
void stream_wake(void);
void stream_rate(int fps);
/// Snapshot of the most recent subscription. No pixels or app values.
NSDictionary * _Nonnull stream_status(void);

// Only value types cross from UIKit to the encoder. A frame's dimensions and
// layer identifiers must come from the same layout, including during rotation.
typedef struct {
    uint32_t context;
    uint64_t layer;
    CGRect frame;
} AppsimMediaWindow;

typedef struct {
    uint64_t homeVersion;
    AppsimMediaWindow windows[16];
    size_t count;
    CGSize points;
    size_t width, height;
    double scale;
} AppsimMediaFrame;

/// The first frame and Home transitions wait for the main queue. Other calls
/// schedule a coalesced refresh and take the latest complete layout.
BOOL appsim_media_frame(AppsimMediaFrame * _Nonnull frame, double scale, BOOL first);
BOOL appsim_media_render(const AppsimMediaFrame * _Nonnull frame, IOSurfaceRef _Nullable destination);
