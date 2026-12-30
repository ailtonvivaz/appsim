#import "microphone_session.h"
#import "microphone_wave.h"
#import "permission_store.h"
#import <AVFoundation/AVFoundation.h>
#import <Speech/SFSpeechRecognizer.h>
#import <objc/runtime.h>
#include <string.h>
#include <time.h>

// One recorder may own the synthetic source, including while paused. No
// audio device, engine, timer per sample, or unbounded PCM buffer is needed.
enum { Rate = 48000, MaxFrames = 60 * Rate };
static const float silence = -160.0f;
@class AppsimMicrophoneRecorder;
static NSObject *gate;
static dispatch_source_t cutoff;
static __weak AppsimMicrophoneRecorder *owner, *lastWriter;
static uint64_t completed;

static BOOL permitted(void) {
    return [appsim_permissions_current()[@"microphone"] isEqual:@"granted"];
}

static BOOL fail(NSError **error, NSInteger code) {
    if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:code userInfo:nil];
    return NO;
}

static uint64_t now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

static NSDictionary *pcmSettings(void) {
    static NSDictionary *settings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        settings = @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(Rate),
                     AVNumberOfChannelsKey: @1, AVLinearPCMBitDepthKey: @16,
                     AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO,
                     AVLinearPCMIsNonInterleaved: @NO, AVAudioFileTypeKey: @(kAudioFileWAVEType)};
    });
    return settings;
}

static BOOL validSettings(NSDictionary *settings) {
    NSDictionary *allowed = pcmSettings();
    if (![settings isKindOfClass:NSDictionary.class] || settings.count > allowed.count + 2 ||
        !settings[AVFormatIDKey] || !settings[AVSampleRateKey] ||
        !settings[AVNumberOfChannelsKey] || !settings[AVLinearPCMBitDepthKey]) return NO;
    for (NSString *key in settings) {
        NSNumber *value = settings[key], *expected = allowed[key];
        if ([key isEqual:AVSampleRateKey] && [value isEqual:@16000]) continue;
        if (([key isEqual:AVEncoderAudioQualityKey] || [key isEqual:AVEncoderBitRateKey]) &&
            [value isKindOfClass:NSNumber.class]) continue;
        if (!expected || ![value isKindOfClass:NSNumber.class] || ![value isEqualToNumber:expected])
            return NO;
        // NSNumber considers true equal to a channel count of one.
        if (expected.boolValue && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID())
            return NO;
    }
    return YES;
}

@interface AppsimMicrophoneRecorder : AVAudioRecorder
- (void)finish:(BOOL)publish;
- (void)checkCutoff;
@end

@implementation AppsimMicrophoneRecorder {
    NSURL *_destination;
    AVAudioFormat *_pcm;
    __weak id<AVAudioRecorderDelegate> _listener;
    uint64_t _start;
    uint32_t _prior;
    BOOL _running, _metering, _assigned;
    float _average, _peak;
}

// These are synthetic allocations only. Neither initializer delegates to
// AVAudioRecorder, whose initializers can open or replace a destination.
- (instancetype)initWithURL:(NSURL *)url settings:(NSDictionary *)settings error:(NSError **)error {
    if (_destination || !validSettings(settings)) {
        fail(error, NSFeatureUnsupportedError);
        return nil;
    }
    // Expo requests a generated name in its cache. Return the actual
    // private temporary URL, retaining the same pinned-inode write policy.
    if ([url isKindOfClass:NSURL.class] && url.isFileURL && !url.baseURL &&
        [url.URLByDeletingLastPathComponent.lastPathComponent isEqual:@"ExpoAudio"] &&
        [url.lastPathComponent hasPrefix:@"recording-"] &&
        [url.pathExtension.lowercaseString isEqual:@"wav"]) {
        url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:url.lastPathComponent]];
    }
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL ||
        ![url.pathExtension.lowercaseString isEqual:@"wav"] || !appsim_microphone_url(url)) {
        fail(error, NSFileWriteInvalidFileNameError);
        return nil;
    }
    _destination = [url copy];
    _pcm = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                          sampleRate:[settings[AVSampleRateKey] doubleValue] channels:1 interleaved:YES];
    if (!_pcm) {
        fail(error, NSFeatureUnsupportedError);
        return nil;
    }
    _average = _peak = silence;
    return self;
}

- (instancetype)initWithURL:(NSURL *)url format:(AVAudioFormat *)format error:(NSError **)error {
    const AudioStreamBasicDescription *asbd =
        [format isKindOfClass:AVAudioFormat.class] ? format.streamDescription : NULL;
    if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM ||
        asbd->mFormatFlags != (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked) ||
        asbd->mSampleRate != Rate || asbd->mChannelsPerFrame != 1 || asbd->mBitsPerChannel != 16 ||
        asbd->mFramesPerPacket != 1 || asbd->mBytesPerPacket != 2 || asbd->mBytesPerFrame != 2) {
        fail(error, NSFeatureUnsupportedError);
        return nil;
    }
    return [self initWithURL:url settings:pcmSettings() error:error];
}

- (NSURL *)url { return _destination; }
- (NSDictionary *)settings {
    NSMutableDictionary *settings = [pcmSettings() mutableCopy];
    settings[AVSampleRateKey] = @(_pcm.sampleRate);
    return settings;
}
- (AVAudioFormat *)format { return _pcm; }
- (id<AVAudioRecorderDelegate>)delegate { @synchronized (gate) { return _listener; } }
- (void)setDelegate:(id<AVAudioRecorderDelegate>)delegate { @synchronized (gate) { _listener = delegate; } }
- (NSArray *)channelAssignments { return nil; }
- (void)setChannelAssignments:(NSArray *)channels {
    @synchronized (gate) {
        _assigned = channels.count != 0;
        if (_assigned) [self finish:NO];
    }
}

// Called under gate. Exclude every pause and bound the multiplication before
// converting nanoseconds to the exact integral frame count used by the WAV.
- (uint32_t)frames {
    if (!_running) return _prior;
    uint64_t elapsed = MIN(now() - _start, 60ull * NSEC_PER_SEC);
    return MIN((uint64_t)MaxFrames, _prior + elapsed * Rate / NSEC_PER_SEC);
}

- (void)checkCutoff {
    if (!_running || owner != self) return;
    uint32_t left = MaxFrames - self.frames;
    if (!left) {
        [self finish:YES];
        return;
    }
    uint64_t delay = ((uint64_t)left * NSEC_PER_SEC + Rate - 1) / Rate;
    dispatch_source_set_timer(cutoff, dispatch_time(DISPATCH_TIME_NOW, delay), DISPATCH_TIME_FOREVER, 0);
}

- (BOOL)prepareToRecord {
    @synchronized (gate) {
        AppsimMicrophoneRecorder *current = owner;
        return _destination && !_assigned && (!current || current == self) &&
               permitted() && appsim_microphone_url(_destination);
    }
}

- (BOOL)record {
    @synchronized (gate) {
        if (![self prepareToRecord]) return NO;
        if (_running) return YES;
        if (owner != self) { _prior = 0; appsim_wave_reset(); }
        owner = self;
        _start = now();
        _running = YES;
        [self checkCutoff];
        return _running;
    }
}

// Scheduled starts have no synthetic clock contract. Never fall back to
// the system implementation, even for an unsupported overload.
- (BOOL)recordAtTime:(NSTimeInterval)time { return NO; }
- (BOOL)recordForDuration:(NSTimeInterval)duration { return NO; }
- (BOOL)recordAtTime:(NSTimeInterval)time forDuration:(NSTimeInterval)duration { return NO; }
- (BOOL)isRecording { @synchronized (gate) { return _running; } }
- (NSTimeInterval)deviceCurrentTime { return (double)now() / NSEC_PER_SEC; }
- (NSTimeInterval)currentTime { @synchronized (gate) { return (double)self.frames / Rate; } }

- (void)pause {
    @synchronized (gate) {
        if (!_running) return;
        _prior = self.frames;
        _running = NO;
        _average = _peak = silence;
        dispatch_source_set_timer(cutoff, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        if (_prior == MaxFrames) [self finish:YES];
    }
}

// Held through publication so stop() returns only after the complete file
// is visible. A stale timer or a second stop cannot finish another recorder.
- (void)finish:(BOOL)publish {
    if (owner != self) return;
    uint32_t frames = self.frames;
    _running = NO;
    _average = _peak = silence;
    dispatch_source_set_timer(cutoff, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    BOOL saved = publish && permitted() && appsim_wave_publish_rate(_destination, MAX(1u, frames), (uint32_t)_pcm.sampleRate);
    appsim_wave_reset();
    _prior = saved ? MAX(1u, frames) : 0;
    if (saved) {
        lastWriter = self;
        completed++;
    }
    owner = nil;
    __weak id<AVAudioRecorderDelegate> recipient = _listener;
    if (recipient) dispatch_async(dispatch_get_main_queue(), ^{
        id<AVAudioRecorderDelegate> listener = recipient;
        if ([listener respondsToSelector:@selector(audioRecorderDidFinishRecording:successfully:)])
            [listener audioRecorderDidFinishRecording:self successfully:saved];
    });
}

- (void)stop { @synchronized (gate) { [self finish:YES]; } }
- (BOOL)deleteRecording {
    @synchronized (gate) {
        if (owner || lastWriter != self || !appsim_microphone_delete(_destination)) return NO;
        lastWriter = nil;
        _prior = 0;
        return YES;
    }
}

- (BOOL)isMeteringEnabled { @synchronized (gate) { return _metering; } }
- (void)setMeteringEnabled:(BOOL)enabled {
    @synchronized (gate) {
        _metering = enabled;
        if (!enabled) _average = _peak = silence;
    }
}
- (void)updateMeters {
    @synchronized (gate) {
        if (_metering && _running && permitted())
            appsim_microphone_meter(self.frames, &_average, &_peak);
        else
            _average = _peak = silence;
    }
}
- (float)averagePowerForChannel:(NSUInteger)channel {
    @synchronized (gate) { return !channel && _metering && _running ? _average : silence; }
}
- (float)peakPowerForChannel:(NSUInteger)channel {
    @synchronized (gate) { return !channel && _metering && _running ? _peak : silence; }
}
@end

// Retain the app's AVAudioSession singleton and its permission adapter.
// Category and activation calls only update this process. They never route
// audio, notify another process or activate an input on the host.
static AVAudioSessionCategory category;
static AVAudioSessionCategoryOptions categoryOptions;

static BOOL configure(AVAudioSessionCategory value, AVAudioSessionMode mode,
                      AVAudioSessionRouteSharingPolicy policy, AVAudioSessionCategoryOptions options,
                      NSError **error) {
    BOOL duplex = [value isEqual:AVAudioSessionCategoryPlayAndRecord];
    if ((!duplex && ![value isEqual:AVAudioSessionCategoryRecord] &&
         ![value isEqual:AVAudioSessionCategoryPlayback] && ![value isEqual:AVAudioSessionCategoryAmbient] &&
         ![value isEqual:AVAudioSessionCategorySoloAmbient]) ||
        ![mode isEqual:AVAudioSessionModeDefault] || policy != AVAudioSessionRouteSharingPolicyDefault ||
        (options & ~(AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDuckOthers |
                     (duplex ? AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionAllowBluetooth : 0))))
        return fail(error, NSFeatureUnsupportedError);
    @synchronized (gate) {
        category = [value copy];
        categoryOptions = options;
    }
    return YES;
}

static BOOL activate(BOOL active, NSUInteger options, NSError **error) {
    if (options && (active || options != AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation))
        return fail(error, NSFeatureUnsupportedError);
    if (!active) {
        @synchronized (gate) { [owner finish:NO]; }
    }
    return YES;
}

typedef void (^ActivationReply)(BOOL, NSError *);
static void asyncActivation(BOOL active, NSUInteger options, ActivationReply reply) {
    NSError *error = nil;
    BOOL success = activate(active, options, &error);
    if (reply) dispatch_async(dispatch_get_main_queue(), ^{ reply(success, error); });
}

@interface AppsimMicrophoneMethods : NSObject
@end
@implementation AppsimMicrophoneMethods
// An unexpected base-class allocation must never fall through to an
// AVFAudio initializer, prepare an output file or start real recording.
// Normal allocations use the independent subclass implementations above.
- (instancetype)initWithURL:(NSURL *)url settings:(NSDictionary *)settings error:(NSError **)error {
    fail(error, NSFeatureUnsupportedError);
    return nil;
}
- (instancetype)initWithURL:(NSURL *)url format:(AVAudioFormat *)format error:(NSError **)error {
    fail(error, NSFeatureUnsupportedError);
    return nil;
}
- (BOOL)prepareToRecord { return NO; }
- (BOOL)record { return NO; }
- (BOOL)recordAtTime:(NSTimeInterval)time { return NO; }
- (BOOL)recordForDuration:(NSTimeInterval)duration { return NO; }
- (BOOL)recordAtTime:(NSTimeInterval)time forDuration:(NSTimeInterval)duration { return NO; }

- (AVAudioSessionCategory)category { @synchronized (gate) { return category; } }
- (AVAudioSessionCategoryOptions)categoryOptions { @synchronized (gate) { return categoryOptions; } }
- (AVAudioSessionMode)mode { return AVAudioSessionModeDefault; }
- (AVAudioSessionRouteSharingPolicy)routeSharingPolicy { return AVAudioSessionRouteSharingPolicyDefault; }
- (BOOL)setCategory:(AVAudioSessionCategory)value error:(NSError **)error {
    return configure(value, AVAudioSessionModeDefault, 0, 0, error);
}
- (BOOL)setCategory:(AVAudioSessionCategory)value withOptions:(AVAudioSessionCategoryOptions)options
              error:(NSError **)error {
    return configure(value, AVAudioSessionModeDefault, 0, options, error);
}
- (BOOL)setCategory:(AVAudioSessionCategory)value mode:(AVAudioSessionMode)mode
            options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    return configure(value, mode, 0, options, error);
}
- (BOOL)setCategory:(AVAudioSessionCategory)value mode:(AVAudioSessionMode)mode
 routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy
            options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    return configure(value, mode, policy, options, error);
}
- (BOOL)setMode:(AVAudioSessionMode)mode error:(NSError **)error {
    return [mode isEqual:AVAudioSessionModeDefault] || fail(error, NSFeatureUnsupportedError);
}
- (BOOL)setActive:(BOOL)active error:(NSError **)error { return activate(active, 0, error); }
- (BOOL)setActive:(BOOL)active withFlags:(NSInteger)flags error:(NSError **)error {
    return activate(active, (NSUInteger)flags, error);
}
- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)error {
    return activate(active, options, error);
}
- (void)activateWithOptions:(NSUInteger)options completionHandler:(ActivationReply)reply {
    asyncActivation(YES, options, reply);
}
- (void)deactivateWithOptions:(NSUInteger)options completionHandler:(ActivationReply)reply {
    asyncActivation(NO, options, reply);
}
- (BOOL)setPreferredInput:(AVAudioSessionPortDescription *)input error:(NSError **)error {
    return !input || fail(error, NSFeatureUnsupportedError);
}
// Recognition is not a synthetic input route. Leave speech permission and
// general AVAudioEngine playback intact while reporting unavailability.
- (BOOL)isAvailable { return NO; }
@end

// Swift's optimized allocation path and Objective-C allocation both need
// the +1 convention. An unconfigured recorder cannot start recording.
static id allocateRecorder(Class receiver, __unused SEL selector) NS_RETURNS_RETAINED {
    // Keep the layout of client-defined subclasses. Their super calls
    // receive the unsupported response instead of using a hardware recorder.
    Class type = receiver == AVAudioRecorder.class ? AppsimMicrophoneRecorder.class : receiver;
    return class_createInstance(type, 0);
}
static id allocateInZone(Class receiver, SEL selector, __unused NSZone *zone) NS_RETURNS_RETAINED {
    return allocateRecorder(receiver, selector);
}
static id newRecorder(Class receiver, SEL selector) NS_RETURNS_RETAINED {
    return [allocateRecorder(receiver, selector) init];
}

static BOOL compatible(Method original, Method substitute) {
    if (!original || !substitute || !method_getImplementation(original) ||
        !method_getImplementation(substitute) ||
        method_getNumberOfArguments(original) != method_getNumberOfArguments(substitute)) return NO;
    for (unsigned i = 0; i <= method_getNumberOfArguments(original); i++) {
        char a[128], b[128];
        if (!i) {
            method_getReturnType(original, a, sizeof a);
            method_getReturnType(substitute, b, sizeof b);
        } else {
            method_getArgumentType(original, i - 1, a, sizeof a);
            method_getArgumentType(substitute, i - 1, b, sizeof b);
        }
        const char *lhs = a + strspn(a, "rnNoORV");
        const char *rhs = b + strspn(b, "rnNoORV");
        if (i == 1 && strchr("@#", *lhs) && strchr("@#", *rhs)) continue;
        if (!strcmp(rhs, @encode(BOOL)) && (!strcmp(lhs, "c") || !strcmp(lhs, "B"))) continue;
        if (!strcmp(rhs, "@?") && !strcmp(lhs, "@")) continue;
        if (strcmp(lhs, rhs) && !(lhs[0] == '@' && rhs[0] == '@' && lhs[1] != '?' && rhs[1] != '?'))
            return NO;
    }
    return YES;
}

static BOOL install(void) {
    Class recorder = AVAudioRecorder.class, synthetic = AppsimMicrophoneRecorder.class;
    Class audio = AVAudioSession.class, speech = SFSpeechRecognizer.class;
    if (!recorder || !audio || !speech || class_getSuperclass(synthetic) != recorder) return NO;
    struct { SEL name; IMP implementation; } constructors[] = {
        {@selector(alloc), (IMP)allocateRecorder},
        {@selector(allocWithZone:), (IMP)allocateInZone},
        {@selector(new), (IMP)newRecorder},
    };
    struct { Class target; SEL name; BOOL optional; } methods[] = {
        {recorder, @selector(initWithURL:settings:error:), NO},
        {recorder, @selector(initWithURL:format:error:), NO},
        {recorder, @selector(prepareToRecord), NO}, {recorder, @selector(record), NO},
        {recorder, @selector(recordAtTime:), NO}, {recorder, @selector(recordForDuration:), NO},
        {recorder, @selector(recordAtTime:forDuration:), NO},
        {audio, @selector(category), NO}, {audio, @selector(categoryOptions), NO},
        {audio, @selector(mode), NO}, {audio, @selector(routeSharingPolicy), NO},
        {audio, @selector(setCategory:error:), NO},
        {audio, @selector(setCategory:withOptions:error:), NO},
        {audio, @selector(setCategory:mode:options:error:), NO},
        {audio, @selector(setCategory:mode:routeSharingPolicy:options:error:), NO},
        {audio, @selector(setMode:error:), NO},
        {audio, @selector(setActive:error:), NO},
        {audio, @selector(setActive:withOptions:error:), NO},
        {audio, @selector(setActive:withFlags:error:), YES},
        {audio, @selector(activateWithOptions:completionHandler:), YES},
        {audio, @selector(deactivateWithOptions:completionHandler:), YES},
        {audio, @selector(setPreferredInput:error:), NO},
        {speech, @selector(isAvailable), NO},
    };
    size_t methodCount = sizeof methods / sizeof *methods;
    size_t constructorCount = sizeof constructors / sizeof *constructors;
    for (size_t i = 0; i < methodCount; ++i) {
        Method method = class_getInstanceMethod(methods[i].target, methods[i].name);
        if (!method && methods[i].optional) continue;
        if (!compatible(method, class_getInstanceMethod(AppsimMicrophoneMethods.class, methods[i].name)))
            return NO;
    }
    for (size_t i = 0; i < constructorCount; ++i) {
        SEL name = constructors[i].name;
        if (!compatible(class_getClassMethod(recorder, name), class_getClassMethod(NSObject.class, name)))
            return NO;
    }
    // The subclass has no initialized AVAudioRecorder implementation to
    // destroy. NSObject still runs the normal ARC ivar destructors.
    SEL plain[] = {@selector(init), NSSelectorFromString(@"dealloc"), @selector(description),
                   @selector(debugDescription), @selector(hash), @selector(isEqual:)};
    for (size_t i = 0; i < sizeof plain / sizeof *plain; ++i) {
        Method source = class_getInstanceMethod(NSObject.class, plain[i]);
        if (!source || !class_addMethod(synthetic, plain[i], method_getImplementation(source),
                                        method_getTypeEncoding(source))) return NO;
    }
    for (size_t i = 0; i < methodCount; ++i) {
        SEL name = methods[i].name;
        Method original = class_getInstanceMethod(methods[i].target, name);
        if (!original) continue;
        IMP replacement = class_getMethodImplementation(AppsimMicrophoneMethods.class, name);
        class_replaceMethod(methods[i].target, name, replacement, method_getTypeEncoding(original));
        if (class_getMethodImplementation(methods[i].target, name) != replacement) return NO;
    }
    for (size_t i = 0; i < constructorCount; ++i) {
        SEL name = constructors[i].name;
        Class factory = object_getClass(recorder);
        Method original = class_getClassMethod(recorder, name);
        class_replaceMethod(factory, name, constructors[i].implementation, method_getTypeEncoding(original));
        if (class_getMethodImplementation(factory, name) != constructors[i].implementation) return NO;
    }
    return YES;
}

BOOL appsim_microphone_session_install(void) {
    static dispatch_once_t once;
    static BOOL installed;
    dispatch_once(&once, ^{
        gate = [NSObject new];
        category = AVAudioSessionCategorySoloAmbient;
        cutoff = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
        if (!gate || !cutoff) return;
        dispatch_source_set_event_handler(cutoff, ^{
            @autoreleasepool { @synchronized (gate) { [owner checkCutoff]; } }
        });
        dispatch_activate(cutoff);
        installed = install();
    });
    return installed;
}

void appsim_microphone_permission_changed(void) {
    @synchronized (gate) { [owner finish:NO]; }
}

NSDictionary *appsim_microphone_session_status(void) {
    @synchronized (gate) {
        NSMutableDictionary *state = [appsim_wave_status() mutableCopy];
        state[@"recording"] = @(owner.isRecording);
        state[@"completed"] = @(completed);
        return state;
    }
}

BOOL appsim_microphone_session_source(NSString *source, NSData *data, BOOL repeat) {
    @synchronized (gate) { return appsim_wave_source(source, data, repeat, owner.frames); }
}
