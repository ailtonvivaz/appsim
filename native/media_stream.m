#import "media_capture.h"
#import "home.h"
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <errno.h>
#include <os/lock.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

enum { HeaderBytes = 13, MaxFrameBytes = 16 * 1024 * 1024, MaxUnits = 1024 };

// No encoder or VideoToolbox dependency is needed by screenshot-only clients.
// Resolve the whole interface once so an unavailable symbol fails the stream
// before sending its success header.
static struct {
    __typeof__(&VTCompressionSessionCreate) create;
    __typeof__(&VTSessionSetProperty) set;
    __typeof__(&VTCompressionSessionPrepareToEncodeFrames) prepare;
    __typeof__(&VTCompressionSessionGetPixelBufferPool) pool;
    __typeof__(&VTCompressionSessionEncodeFrameWithOutputHandler) encode;
    __typeof__(&VTCompressionSessionInvalidate) invalidate;
    CFStringRef lowLatency, realTime, reorder, profile, high, fps, interval, bitrate;
} video;

static BOOL load_video(void) {
    static dispatch_once_t once;
    static BOOL ready;
    dispatch_once(&once, ^{
        void *library = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox",
                               RTLD_LAZY | RTLD_LOCAL);
        if (!library) return;
#define LOAD_FUNCTION(field, name) if (!(video.field = dlsym(library, #name))) return
#define LOAD_KEY(field, name) do { \
    const CFStringRef *key = dlsym(library, #name); \
    if (!key || !(video.field = *key)) return; \
} while (0)
        LOAD_FUNCTION(create, VTCompressionSessionCreate);
        LOAD_FUNCTION(set, VTSessionSetProperty);
        LOAD_FUNCTION(prepare, VTCompressionSessionPrepareToEncodeFrames);
        LOAD_FUNCTION(pool, VTCompressionSessionGetPixelBufferPool);
        LOAD_FUNCTION(encode, VTCompressionSessionEncodeFrameWithOutputHandler);
        LOAD_FUNCTION(invalidate, VTCompressionSessionInvalidate);
        LOAD_KEY(lowLatency, kVTVideoEncoderSpecification_EnableLowLatencyRateControl);
        LOAD_KEY(realTime, kVTCompressionPropertyKey_RealTime);
        LOAD_KEY(reorder, kVTCompressionPropertyKey_AllowFrameReordering);
        LOAD_KEY(profile, kVTCompressionPropertyKey_ProfileLevel);
        LOAD_KEY(high, kVTProfileLevel_H264_High_AutoLevel);
        LOAD_KEY(fps, kVTCompressionPropertyKey_ExpectedFrameRate);
        LOAD_KEY(interval, kVTCompressionPropertyKey_MaxKeyFrameInterval);
        LOAD_KEY(bitrate, kVTCompressionPropertyKey_AverageBitRate);
#undef LOAD_KEY
#undef LOAD_FUNCTION
        ready = YES;
    });
    return ready;
}

typedef struct {
    VTCompressionSessionRef session;
    CVPixelBufferRef previous;
    size_t width, height;
    int64_t index;
} Encoder;

static void reset_encoder(Encoder *encoder) {
    if (encoder->session) {
        video.invalidate(encoder->session);
        CFRelease(encoder->session);
    }
    if (encoder->previous) CVPixelBufferRelease(encoder->previous);
    *encoder = (Encoder){0};
}

static BOOL configure(Encoder *encoder, const AppsimMediaFrame *frame, int fps, int bitrate) {
    if (encoder->width == frame->width && encoder->height == frame->height) return YES;
    // A new session on rotation supplies fresh parameter sets and a key frame.
    reset_encoder(encoder);
    NSDictionary *spec = @{(__bridge id)video.lowLatency: @YES};
    NSDictionary *pixels = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey: @(frame->width), (id)kCVPixelBufferHeightKey: @(frame->height),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    if (video.create(NULL, (int)frame->width, (int)frame->height, kCMVideoCodecType_H264,
                     (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)pixels,
                     NULL, NULL, NULL, &encoder->session) || !encoder->session) return NO;
    VTCompressionSessionRef session = encoder->session;
    video.set(session, video.realTime, kCFBooleanTrue);
    video.set(session, video.reorder, kCFBooleanFalse);
    video.set(session, video.profile, video.high);
    video.set(session, video.fps, (__bridge CFNumberRef)@(fps));
    video.set(session, video.interval, (__bridge CFNumberRef)@(fps * 5));
    video.set(session, video.bitrate, (__bridge CFNumberRef)@(bitrate));
    if (video.prepare(session) || !video.pool(session)) return NO;
    encoder->width = frame->width;
    encoder->height = frame->height;
    return YES;
}

static CVPixelBufferRef capture(Encoder *encoder, const AppsimMediaFrame *frame) CF_RETURNS_RETAINED {
    NSDictionary *limit = @{(id)kCVPixelBufferPoolAllocationThresholdKey: @4};
    CVPixelBufferRef pixels = NULL;
    CVPixelBufferPoolRef pool = video.pool(encoder->session);
    if (!pool || CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            NULL, pool, (__bridge CFDictionaryRef)limit, &pixels) || !pixels ||
        !appsim_media_render(frame, CVPixelBufferGetIOSurface(pixels))) {
        if (pixels) CVPixelBufferRelease(pixels);
        return NULL;
    }
    return pixels;
}

// Compare only visible BGRA bytes. Pool alignment and padding can vary.
static BOOL unchanged(Encoder *encoder, CVPixelBufferRef current) {
    CVPixelBufferRef previous = encoder->previous;
    CVPixelBufferLockFlags flags = kCVPixelBufferLock_ReadOnly;
    if (!previous || CVPixelBufferLockBaseAddress(previous, flags)) return NO;
    if (CVPixelBufferLockBaseAddress(current, flags)) {
        CVPixelBufferUnlockBaseAddress(previous, flags);
        return NO;
    }
    const uint8_t *a = CVPixelBufferGetBaseAddress(previous), *b = CVPixelBufferGetBaseAddress(current);
    size_t strideA = CVPixelBufferGetBytesPerRow(previous), strideB = CVPixelBufferGetBytesPerRow(current);
    size_t bytes = encoder->width * 4;
    BOOL same = a && b && strideA >= bytes && strideB >= bytes;
    for (size_t row = 0; same && row < encoder->height; row++)
        same = memcmp(a + row * strideA, b + row * strideB, bytes) == 0;
    CVPixelBufferUnlockBaseAddress(current, flags);
    CVPixelBufferUnlockBaseAddress(previous, flags);
    return same;
}

// Build a complete, bounded Annex B packet before making any part visible to
// the client. VideoToolbox returns length-prefixed NALs in a possibly segmented
// block buffer. Copy each payload directly into its final storage.
static uint8_t *append_unit(NSMutableData *packet, size_t size) {
    static const uint8_t start[] = {0, 0, 0, 1};
    if (!size || size > MaxFrameBytes ||
        packet.length + sizeof start + size > HeaderBytes + MaxFrameBytes) return NULL;
    [packet appendBytes:start length:sizeof start];
    NSUInteger offset = packet.length;
    [packet increaseLengthBy:size];
    return (uint8_t *)packet.mutableBytes + offset;
}

static NSData *packet_for_sample(CMSampleBufferRef sample, BOOL first, double time) {
    if (!sample || !CMSampleBufferDataIsReady(sample) || !isfinite(time) || time < 0) return nil;
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, NO);
    BOOL key = ![attachments.firstObject[(id)kCMSampleAttachmentKey_NotSync] boolValue];
    if (first && !key) return nil;
    CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (!data || !format) return nil;
    size_t length = CMBlockBufferGetDataLength(data), parameters = 0;
    int prefix = 0;
    if (!length || length > MaxFrameBytes ||
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, NULL, NULL, &parameters, &prefix) ||
        (prefix != 1 && prefix != 2 && prefix != 4) || parameters > MaxUnits) return nil;

    NSMutableData *packet = [NSMutableData dataWithLength:HeaderBytes];
    size_t units = 0;
    if (key) {
        if (parameters < 2) return nil;
        for (size_t i = 0; i < parameters; i++) {
            const uint8_t *bytes;
            size_t size;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &bytes, &size, NULL, NULL)
                    || !bytes) return nil;
            uint8_t *destination = append_unit(packet, size);
            if (!destination) return nil;
            memcpy(destination, bytes, size);
            units++;
        }
    }
    size_t prefixBytes = (size_t)prefix;
    for (size_t offset = 0; offset < length;) {
        uint32_t encoded = 0;
        uint8_t *field = (uint8_t *)&encoded + sizeof encoded - prefixBytes;
        if (++units > MaxUnits || length - offset < prefixBytes ||
            CMBlockBufferCopyDataBytes(data, offset, prefixBytes, field)) return nil;
        offset += prefixBytes;
        size_t size = CFSwapInt32BigToHost(encoded);
        if (size > length - offset) return nil;
        uint8_t *destination = append_unit(packet, size);
        if (!destination || CMBlockBufferCopyDataBytes(data, offset, size, destination)) return nil;
        offset += size;
    }
    uint8_t *header = packet.mutableBytes;
    uint32_t count = CFSwapInt32HostToLittle((uint32_t)(packet.length - HeaderBytes));
    uint64_t timestamp;
    memcpy(&timestamp, &time, sizeof timestamp);
    timestamp = CFSwapInt64HostToLittle(timestamp);
    memcpy(header, &count, sizeof count);
    header[4] = key ? 1 : 0;
    memcpy(header + 5, &timestamp, sizeof timestamp);
    return packet;
}

// One serial producer publishes a bounded snapshot for the control reader.
// No history, application strings, payloads or socket identifiers survive.
typedef struct {
    uint64_t subscription, frames, unchanged, keyframes, captureMisses, dropped, timeouts, restarts;
} StreamCounts;
static os_unfair_lock status_lock = OS_UNFAIR_LOCK_INIT;
static StreamCounts latest;
static NSString *phase;

static void publish(StreamCounts counts, NSString *state) {
    os_unfair_lock_lock(&status_lock);
    latest = counts;
    phase = state;
    os_unfair_lock_unlock(&status_lock);
}

NSDictionary *stream_status(void) {
    os_unfair_lock_lock(&status_lock);
    StreamCounts counts = latest;
    NSString *state = phase;
    os_unfair_lock_unlock(&status_lock);
    return @{@"subscription": @(counts.subscription), @"state": state ?: @"idle",
             @"unchanged": @(counts.unchanged), @"frames": @(counts.frames), @"keyframes": @(counts.keyframes),
             @"capture_misses": @(counts.captureMisses), @"dropped": @(counts.dropped),
             @"timeouts": @(counts.timeouts), @"restarts": @(counts.restarts)};
}

typedef enum { FrameIdle, FrameSent, FrameCaptureMiss, FrameDropped, FrameEncodeError,
               FrameTimeout, FrameInvalid, FrameWriteFailed } FrameResult;

static FrameResult encode_frame(Encoder *encoder, CVPixelBufferRef pixels, int fps, double time,
                                uint32_t waitMs, NSData **output) {
    // A late callback can only finish its own in-memory packet. In particular,
    // it cannot write to a descriptor reused by a later subscription.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *packet;
    __block FrameResult outcome = FrameEncodeError;
    BOOL first = !encoder->previous;
#if defined(APPSIM_TEST_HOOKS)
    // Exercise a genuinely late signal without blocking the hardware callback
    // or retaining a pixel buffer. This marker is absent from release builds.
    NSString *base = [NSString stringWithUTF8String:getenv("APPSIM_DIR")];
    NSString *marker = [base stringByAppendingPathComponent:@"state/delay-encoder"];
    uint32_t delayMs = access(marker.fileSystemRepresentation, F_OK) == 0 ? 1250 : 0;
    if (!first && !delayMs) {
        NSString *shortWait = [base stringByAppendingPathComponent:@"state/late-encoder-update"];
        if (access(shortWait.fileSystemRepresentation, F_OK) == 0) delayMs = 650;
    }
#endif
    CMTime pts = CMTimeMake(encoder->index++, fps);
    OSStatus status = video.encode(encoder->session, pixels, pts, kCMTimeInvalid, NULL, NULL,
        ^(OSStatus result, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
            @autoreleasepool {
                if (!result) {
                    if (flags & kVTEncodeInfo_FrameDropped) outcome = FrameDropped;
                    else {
                        packet = packet_for_sample(sample, first, time);
                        outcome = packet ? FrameSent : FrameInvalid;
                    }
                }
#if defined(APPSIM_TEST_HOOKS)
                if (delayMs) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        dispatch_semaphore_signal(done);
                    });
                    return;
                }
#endif
                dispatch_semaphore_signal(done);
            }
        });
    if (status) return FrameEncodeError;
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, waitMs * NSEC_PER_MSEC)))
        return FrameTimeout;
    *output = packet;
    return outcome;
}

static BOOL write_packet(int fd, NSData *packet) {
    size_t left = packet.length;
    if (!left) return NO;
    const uint8_t *bytes = packet.bytes;
    double deadline = CACurrentMediaTime() + 2;
    while (left) {
        double remaining = deadline - CACurrentMediaTime();
        if (remaining <= 0) return NO;
        ssize_t sent = send(fd, bytes, left, MSG_DONTWAIT);
        if (sent > 0) {
            left -= (size_t)sent;
            bytes += sent;
        } else if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd socket = {.fd = fd, .events = POLLOUT};
            int result = poll(&socket, 1, (int)ceil(remaining * 1000));
            if (result < 0 && errno == EINTR) continue;
            if (result <= 0 || !(socket.revents & POLLOUT)) return NO;
        } else if (!sent || errno != EINTR) {
            return NO;
        }
    }
    return YES;
}

static BOOL send_header(int fd, NSDictionary *header) {
    NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:header options:0 error:nil] mutableCopy];
    [line appendBytes:"\n" length:1];
    return write_packet(fd, line);
}

static BOOL disconnected(int fd) {
    uint8_t byte;
    ssize_t result = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
    return result == 0 || (result < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR);
}

static FrameResult send_frame(int fd, Encoder *encoder, const AppsimMediaFrame *frame,
                              int fps, double time, uint32_t waitMs, StreamCounts *counts) {
    CVPixelBufferRef pixels = capture(encoder, frame);
    if (!pixels) return FrameCaptureMiss;
    if (unchanged(encoder, pixels)) {
        CVPixelBufferRelease(pixels);
        return FrameIdle;
    }
    NSData *packet;
    FrameResult result = encode_frame(encoder, pixels, fps, time, waitMs, &packet);
    if (result != FrameSent || !write_packet(fd, packet)) {
        CVPixelBufferRelease(pixels);
        return result == FrameSent ? FrameWriteFailed : result;
    }
    counts->frames++;
    if (((const uint8_t *)packet.bytes)[4]) counts->keyframes++;
    // Only suppress duplicates of a delivered frame. After an encoder drop,
    // sample the app again even if the screen has since become stationary.
    if (encoder->previous) CVPixelBufferRelease(encoder->previous);
    encoder->previous = pixels;
    return FrameSent;
}

// One active encoder, one outstanding wake. Commands arriving while the
// socket is blocked cannot build up a backlog of extra captures.
static os_unfair_lock wake_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_semaphore_t receiver;
static BOOL signaled;
static int rateLimit;

static void signal_locked(void) {
    if (receiver && !signaled) {
        signaled = YES;
        dispatch_semaphore_signal(receiver);
    }
}

void stream_wake(void) {
    os_unfair_lock_lock(&wake_lock);
    signal_locked();
    os_unfair_lock_unlock(&wake_lock);
}

void stream_rate(int fps) {
    os_unfair_lock_lock(&wake_lock);
    if (receiver && rateLimit != fps) {
        rateLimit = fps;
        signal_locked();
    }
    os_unfair_lock_unlock(&wake_lock);
}

// A wake cancels idle backoff, never the spacing between capture starts.
// Recompute after every signal so restoring full speed interrupts a long
// wait. A timed sample still runs even if no more commands arrive.
static double next_capture(dispatch_semaphore_t wake, double last, double *changed,
                           int fps, double retryAfter) {
    for (;;) {
        os_unfair_lock_lock(&wake_lock);
        int limit = rateLimit;
        double now = CACurrentMediaTime();
        double idle = last - *changed;
        double period = 1.0 / (limit ? MIN(limit, fps) : fps);
        if (idle > 1) period = MAX(period, idle > 10 ? 0.5 : 0.2);
        double remaining = MAX(last + period, retryAfter) - now;
        os_unfair_lock_unlock(&wake_lock);
        if (remaining <= 0) return now;
        dispatch_time_t due = dispatch_time(DISPATCH_TIME_NOW, (int64_t)ceil(remaining * NSEC_PER_SEC));
        if (!dispatch_semaphore_wait(wake, due)) {
            os_unfair_lock_lock(&wake_lock);
            signaled = NO;
            os_unfair_lock_unlock(&wake_lock);
            *changed = CACurrentMediaTime();
        }
    }
}

static NSString *run_stream(int fd, dispatch_semaphore_t wake, Encoder *encoder,
                            AppsimMediaFrame frame, int fps, int bitrate, StreamCounts *counts) {
    NSString *stop = @"reader_closed";
    double changed = CACurrentMediaTime();
    int misses = 0, consecutiveTimeouts = 0;
    double start = changed, retryAfter = 0;
    BOOL first = YES;
    for (;;) @autoreleasepool {
        if (!first) start = next_capture(wake, start, &changed, fps, retryAfter);
        if (disconnected(fd)) break;
        BOOL valid = first || appsim_media_frame(&frame, frame.scale, NO);
        first = NO;
        if (valid && !configure(encoder, &frame, fps, bitrate)) {
            stop = @"setup_failed";
            break;
        }
        // An established stream can resample sooner than a cold encoder.
        // Allow more time for recovery, cold starts and a new layout.
        uint32_t waitMs = 1000;
        if (encoder->previous) waitMs = 250;
        else if (counts->frames && consecutiveTimeouts == 1) waitMs = 500;
        FrameResult result = valid ? send_frame(fd, encoder, &frame, fps, start, waitMs, counts)
                                   : FrameCaptureMiss;
        if (result == FrameCaptureMiss || result == FrameDropped) {
            if (result == FrameDropped) counts->dropped++;
            else counts->captureMisses++;
            if (++misses > 100) {
                stop = @"no_frames";
                break;
            }
            publish(*counts, @"running");
            retryAfter = CACurrentMediaTime() + 0.05;
            continue;
        }
        if (result == FrameEncodeError) { stop = @"encode_failed"; break; }
        if (result == FrameTimeout) {
            counts->timeouts++;
            if (++consecutiveTimeouts > 2) {
                stop = @"encode_timeout";
                break;
            }
            // No packet bytes have reached the socket. The hardware may have
            // advanced its reference pictures, so never resume with a delta.
            // Re-read layout and capture a new keyframe on this same stream.
            reset_encoder(encoder);
            counts->restarts++;
            publish(*counts, @"running");
            continue;
        }
        if (result == FrameInvalid) { stop = @"invalid_frame"; break; }
        if (result == FrameWriteFailed) { stop = @"write_failed"; break; }
        misses = 0;
        if (result == FrameIdle) {
            counts->unchanged++;
            publish(*counts, @"running");
        } else if (result == FrameSent) {
            consecutiveTimeouts = 0;
            publish(*counts, @"running");
            changed = start;
        }
        // A Home bitmap can only change through a new presentation version.
        // Keep checking for socket closure without sampling the hidden app.
        while (frame.homeVersion && frame.homeVersion == appsim_home_version()) {
            if (disconnected(fd)) return @"reader_closed";
            if (!dispatch_semaphore_wait(wake, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC))) {
                os_unfair_lock_lock(&wake_lock);
                signaled = NO;
                os_unfair_lock_unlock(&wake_lock);
            }
            changed = CACurrentMediaTime();
        }
    }
    return stop;
}

void stream_serve(int fd, int fps, int bitrate, double scale) {
    if (fps < 1 || fps > 60 || (scale != 1 && scale != 2 && scale != 3)) {
        send_header(fd, @{@"error": @"invalid_request"});
        return;
    }
    static uint64_t ordinal;
    StreamCounts counts = {.subscription = ++ordinal};
    publish(counts, @"running");
    if (!bitrate) bitrate = (int)(1500000 * scale * scale);
    AppsimMediaFrame frame;
    Encoder encoder = {0};
    if (!load_video() || !appsim_media_frame(&frame, scale, YES) ||
        !configure(&encoder, &frame, fps, bitrate)) {
        publish(counts, @"setup_failed");
        reset_encoder(&encoder);
        send_header(fd, @{@"error": @"stream_failed"});
        return;
    }
    NSDictionary *details = @{
        @"codec": @"h264", @"format": @"annexb", @"fps": @(fps), @"scale": @((int)scale),
        @"pixels": @[@(frame.width), @(frame.height)],
        @"points": @[@(frame.points.width), @(frame.points.height)]
    };
    // Install before acknowledging the subscription. A rate command can
    // arrive on another socket as soon as the reader sees the header.
    dispatch_semaphore_t wake = dispatch_semaphore_create(0);
    os_unfair_lock_lock(&wake_lock);
    receiver = wake;
    rateLimit = 0;
    signaled = NO;
    os_unfair_lock_unlock(&wake_lock);
    if (send_header(fd, @{@"ok": details})) {
        NSProcessInfo *process = NSProcessInfo.processInfo;
        id activity = [process beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                                reason:@"Streaming app frames"];
        NSString *state = run_stream(fd, wake, &encoder, frame, fps, bitrate, &counts);
        publish(counts, state);
        [process endActivity:activity];
    } else {
        publish(counts, @"write_failed");
    }
    os_unfair_lock_lock(&wake_lock);
    receiver = nil;
    os_unfair_lock_unlock(&wake_lock);
    reset_encoder(&encoder);
}
