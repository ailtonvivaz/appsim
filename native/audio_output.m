#import "audio_output.h"

#import <AVFAudio/AVFAudio.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>

// A generation owns one rolling buffer. No callback waits for the reader,
// writes to a file or encodes a control reply.
enum { PacketFrames = 1024, Capacity = 128, PageLimit = 16, MaxRender = 16384 };
typedef struct {
    uint64_t id, stream;
    double seconds;
    uint32_t rate, frames;
    int16_t samples[PacketFrames];
} Packet;
static Packet packets[Capacity];
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static uint64_t latest;
static _Atomic uint64_t dropped, skipped, streams;
static BOOL installed;

static void capture(AVAudioPCMBuffer *buffer, uint64_t stream, double seconds) {
    AVAudioFormat *format = buffer.format;
    uint32_t frames = buffer.frameLength, channels = format.channelCount;
    if (!frames) return;
    if (frames > MaxRender || frames > buffer.frameCapacity || !isfinite(seconds) || seconds <= 0 ||
        (format.sampleRate != 44100 && format.sampleRate != 48000) ||
        (channels != 1 && channels != 2) ||
        (format.commonFormat != AVAudioPCMFormatFloat32 && format.commonFormat != AVAudioPCMFormatInt16)) {
        skipped++;
        return;
    }
    BOOL floating = format.commonFormat == AVAudioPCMFormatFloat32;
    size_t stride = format.interleaved ? channels : 1;
    const AudioBufferList *list = buffer.audioBufferList;
    uint32_t buffers = format.interleaved ? 1 : channels;
    if (!list || list->mNumberBuffers != buffers) {
        skipped++;
        return;
    }
    for (unsigned i = 0; i < buffers; i++) {
        const AudioBuffer *b = &list->mBuffers[i];
        if (!b->mData || b->mNumberChannels != stride ||
            b->mDataByteSize < frames * stride * (floating ? sizeof(float) : sizeof(int16_t))) {
            skipped++;
            return;
        }
    }
    Packet part = {.stream = stream, .rate = (uint32_t)format.sampleRate};
    for (uint32_t first = 0; first < frames; first += PacketFrames) {
        part.frames = MIN(PacketFrames, frames - first);
        part.seconds = seconds + (double)first / part.rate;
        for (uint32_t i = 0; i < part.frames; i++) {
            float sum = 0;
            for (uint32_t c = 0; c < channels; c++) {
                const void *data = list->mBuffers[buffers == 1 ? 0 : c].mData;
                size_t offset = stride * (first + i) + (stride > 1 ? c : 0);
                sum += floating ? ((const float *)data)[offset] * 32768 : ((const int16_t *)data)[offset];
            }
            part.samples[i] = !isfinite(sum) ? 0 :
                (int16_t)lrintf(fminf(32767, fmaxf(-32768, sum / channels)));
        }
        if (!os_unfair_lock_trylock(&lock)) {
            dropped++;
            continue;
        }
        part.id = ++latest;
        packets[(part.id - 1) % Capacity] = part;
        os_unfair_lock_unlock(&lock);
    }
}

// Each engine has a small token that outlives its mixer callback. An input
// node request permanently disqualifies the engine, even after reconnection.
// Never ask for an input node or instantiate a mixer to observe a graph.
@interface AppsimOutputToken : NSObject {
@public
    uint64_t stream;
    _Atomic bool input;
}
@end
@implementation AppsimOutputToken
@end

static char tokenKey, tapKey;
static AppsimOutputToken *tokenFor(AVAudioEngine *engine) {
    AppsimOutputToken *token = objc_getAssociatedObject(engine, &tokenKey);
    if (token) return token;
    @synchronized (engine) {
        token = objc_getAssociatedObject(engine, &tokenKey);
        if (!token) {
            token = [AppsimOutputToken new];
            token->stream = ++streams;
            objc_setAssociatedObject(engine, &tokenKey, token, OBJC_ASSOCIATION_RETAIN);
        }
        return token;
    }
}

static AVAudioInputNode *(*originalInput)(AVAudioEngine *, SEL);
static AVAudioInputNode *inputRequested(AVAudioEngine *engine, SEL cmd) {
    tokenFor(engine)->input = true;
    return originalInput(engine, cmd);
}

// In offline manual rendering the caller already has the exact final mix.
// Observing successful returns avoids reserving a bus or altering that mix.
typedef AVAudioEngineManualRenderingStatus RenderStatus;
static RenderStatus (*originalRender)(AVAudioEngine *, SEL, AVAudioFrameCount, AVAudioPCMBuffer *, NSError **);
static RenderStatus rendered(AVAudioEngine *engine, SEL cmd, AVAudioFrameCount frames,
                             AVAudioPCMBuffer *buffer, NSError **error) {
    double seconds = CACurrentMediaTime();
    RenderStatus status = originalRender(engine, cmd, frames, buffer, error);
    if (status == AVAudioEngineManualRenderingStatusSuccess && buffer.frameLength) {
        AppsimOutputToken *token = tokenFor(engine);
        if (!token->input) capture(buffer, token->stream, seconds);
        else skipped++;
    }
    return status;
}

// A mixer's bus can host only one tap. Remember application ownership before
// start and yield the bus to a later application tap. Never remove its tap.
static void (*originalTap)(AVAudioMixerNode *, SEL, AVAudioNodeBus, AVAudioFrameCount,
                           AVAudioFormat *, AVAudioNodeTapBlock);
static BOOL (*originalSafeTap)(AVAudioMixerNode *, SEL, AVAudioNodeBus, AVAudioFrameCount,
                              AVAudioFormat *, NSError **, AVAudioNodeTapBlock);
static void (*originalRemove)(AVAudioMixerNode *, SEL, AVAudioNodeBus);
static _Thread_local BOOL attaching;

static void giveBusToApp(AVAudioMixerNode *node, AVAudioNodeBus bus) {
    if (bus || attaching) return;
    NSNumber *owned = objc_getAssociatedObject(node, &tapKey);
    objc_setAssociatedObject(node, &tapKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (owned.boolValue) originalRemove(node, @selector(removeTapOnBus:), 0);
}

static void appTap(AVAudioMixerNode *node, SEL cmd, AVAudioNodeBus bus, AVAudioFrameCount size,
                   AVAudioFormat *format, AVAudioNodeTapBlock block) {
    @synchronized (node) {
        giveBusToApp(node, bus);
        originalTap(node, cmd, bus, size, format, block);
    }
}

static BOOL appSafeTap(AVAudioMixerNode *node, SEL cmd, AVAudioNodeBus bus, AVAudioFrameCount size,
                       AVAudioFormat *format, NSError **error, AVAudioNodeTapBlock block) {
    @synchronized (node) {
        giveBusToApp(node, bus);
        return originalSafeTap(node, cmd, bus, size, format, error, block);
    }
}

static void appRemove(AVAudioMixerNode *node, SEL cmd, AVAudioNodeBus bus) {
    @synchronized (node) {
        if (!bus && !attaching)
            objc_setAssociatedObject(node, &tapKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        originalRemove(node, cmd, bus);
    }
}

static BOOL attach(AVAudioEngine *engine, AppsimOutputToken *token) {
    AVAudioOutputNode *output = nil;
    for (AVAudioNode *node in engine.attachedNodes) {
        if ([node isKindOfClass:AVAudioInputNode.class]) return NO;
        if ([node isKindOfClass:AVAudioOutputNode.class]) output = (AVAudioOutputNode *)node;
    }
    if (!output || token->input) return NO;
    AVAudioConnectionPoint *source = [engine inputConnectionPointForNode:output inputBus:0];
    if (source.bus || ![source.node isKindOfClass:AVAudioMixerNode.class]) return NO;
    AVAudioMixerNode *node = (AVAudioMixerNode *)source.node;
    @synchronized (node) {
        NSNumber *owned = objc_getAssociatedObject(node, &tapKey);
        if (owned) return owned.boolValue;
        AVAudioNodeTapBlock tap = ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
            if (token->input) return;
            // Manual pulls may have a sample timeline but no host timestamp.
            double seconds = when.hostTimeValid && when.hostTime ?
                [AVAudioTime secondsForHostTime:when.hostTime] :
                CACurrentMediaTime() - buffer.frameLength / buffer.format.sampleRate;
            capture(buffer, token->stream, seconds);
        };
        attaching = YES;
        @try {
            if (originalSafeTap) {
                SEL safe = NSSelectorFromString(@"installTapOnBus:bufferSize:format:error:block:");
                if (!originalSafeTap(node, safe, 0, PacketFrames, nil, NULL, tap)) return NO;
            } else {
                originalTap(node, @selector(installTapOnBus:bufferSize:format:block:),
                            0, PacketFrames, nil, tap);
            }
            objc_setAssociatedObject(node, &tapKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return YES;
        } @finally {
            attaching = NO;
        }
    }
}

static BOOL (*originalStart)(AVAudioEngine *, SEL, NSError **);
static BOOL started(AVAudioEngine *engine, SEL cmd, NSError **error) {
    if (!originalStart(engine, cmd, error)) return NO;
    if (engine.isInManualRenderingMode &&
        engine.manualRenderingMode == AVAudioEngineManualRenderingModeOffline) return YES;
    @try {
        if (!attach(engine, tokenFor(engine))) skipped++;
    } @catch (__unused NSException *exception) {
        // An unavailable bus must not turn successful app playback into failure.
        skipped++;
    }
    return YES;
}

// Add inherited methods to the mixer subclass. In particular, the tap methods
// on input nodes must remain untouched.
static BOOL observe(Class type, SEL name, IMP replacement, IMP *original, unsigned arguments) {
    Method method = class_getInstanceMethod(type, name);
    if (!method || method_getNumberOfArguments(method) != arguments + 2) return NO;
    *original = method_getImplementation(method);
    if (!*original) return NO;
    if (class_addMethod(type, name, replacement, method_getTypeEncoding(method))) return YES;
    if (method == class_getInstanceMethod(class_getSuperclass(type), name)) return NO;
    return method_setImplementation(method, replacement) == *original;
}

BOOL appsim_audio_output_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class mixer = AVAudioMixerNode.class, engine = AVAudioEngine.class;
        SEL safe = NSSelectorFromString(@"installTapOnBus:bufferSize:format:error:block:");
        installed =
            observe(mixer, @selector(removeTapOnBus:), (IMP)appRemove, (IMP *)&originalRemove, 1) &&
            observe(mixer, @selector(installTapOnBus:bufferSize:format:block:),
                    (IMP)appTap, (IMP *)&originalTap, 4) &&
            (!class_getInstanceMethod(mixer, safe) ||
                observe(mixer, safe, (IMP)appSafeTap, (IMP *)&originalSafeTap, 5)) &&
            observe(engine, @selector(inputNode), (IMP)inputRequested, (IMP *)&originalInput, 0) &&
            observe(engine, @selector(renderOffline:toBuffer:error:),
                    (IMP)rendered, (IMP *)&originalRender, 3) &&
            observe(engine, @selector(startAndReturnError:), (IMP)started, (IMP *)&originalStart, 1);
    });
    return installed;
}

NSDictionary *appsim_audio_output_command(NSDictionary *request) {
    BOOL read = [request[@"cmd"] isEqual:@"audio_samples"];
    if (!read && ![request[@"cmd"] isEqual:@"audio_output"]) return nil;
    if (!installed) return @{@"error": @"unsupported"};
    uint64_t after = [request[@"after"] unsignedLongLongValue];
    NSUInteger limit = request[@"limit"] ? [request[@"limit"] unsignedIntegerValue] : PageLimit;
    if (limit < 1 || limit > PageLimit) return @{@"error": @"invalid_request"};
    Packet page[PageLimit];
    os_unfair_lock_lock(&lock);
    uint64_t end = latest;
    uint64_t first = end > Capacity ? end - Capacity + 1 : (end ? 1 : 0);
    uint64_t lost = first && after < first - 1 ? first - 1 - after : 0;
    uint64_t cursor = after + lost;
    NSUInteger count = read && cursor < end ? MIN(limit, end - cursor) : 0;
    for (NSUInteger i = 0; i < count; i++) page[i] = packets[(cursor + i) % Capacity];
    os_unfair_lock_unlock(&lock);
    if (!read) {
        return @{@"source": @"av_audio_engine", @"encoding": @"pcm_s16le", @"channels": @1,
                 @"oldest": @(first), @"latest": @(end), @"dropped": @(atomic_load(&dropped)),
                 @"skipped": @(atomic_load(&skipped))};
    }
    if (after > end) return @{@"error": @"invalid_request"};
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        Packet *p = &page[i];
        NSData *pcm = [NSData dataWithBytes:p->samples length:p->frames * sizeof(int16_t)];
        [items addObject:@{@"id": @(p->id), @"stream": @(p->stream), @"captured_seconds": @(p->seconds),
                           @"sample_rate": @(p->rate), @"frames": @(p->frames),
                           @"pcm": [pcm base64EncodedStringWithOptions:0]}];
    }
    uint64_t next = cursor + count;
    return @{@"after": @(after), @"next": @(next), @"more": next < end ? @YES : @NO,
             @"lost": @(lost), @"packets": items};
}
