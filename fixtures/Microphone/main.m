#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <sys/stat.h>

#if !TARGET_OS_SIMULATOR
#error This fixture is only for simulator builds.
#endif

// Fail closed even when this bundle is launched directly. An environment
// variable alone must never be enough to request access or start recording.
static BOOL agentCode(const void *address) {
    const char *agent = getenv("APPSIM_AGENT");
    Dl_info origin = {0};
    return agent && address && dladdr(address, &origin) && origin.dli_fname &&
        !strcmp(agent, origin.dli_fname);
}

static BOOL installed(Class type, SEL selector) {
    Method method = type ? class_getInstanceMethod(type, selector) : NULL;
    IMP imp = method ? method_getImplementation(method) : NULL;
    if (!imp) return NO;
    if (agentCode((const void *)imp)) return YES;
    // A block-based permission adapter has a system trampoline. The invoke
    // function in the Objective-C block ABI must itself belong to the agent.
    struct BlockHeader { void *isa; int flags, reserved; void (*invoke)(void); };
    id block = imp_getBlock(imp);
    const struct BlockHeader *header = (__bridge const struct BlockHeader *)block;
    return header && agentCode((const void *)header->invoke);
}

static BOOL sessionAdapter(Class type) {
    return installed(type, @selector(setCategory:mode:options:error:)) &&
        installed(type, @selector(setActive:error:));
}

static Class recorderAdapter(void) {
    const char *base = getenv("APPSIM_DIR"), *agent = getenv("APPSIM_AGENT");
    if (!base || !agent || !getenv("APPSIM_SOCK") ||
        ![@(agent) isEqualToString:[@(base) stringByAppendingPathComponent:@"bin/agent.dylib"]]) return Nil;
    NSString *expected = [@(base) stringByAppendingPathComponent:@"home/tmp"];
    NSURL *temp = NSFileManager.defaultManager.temporaryDirectory;
    if (![temp.path.stringByStandardizingPath isEqual:expected.stringByStandardizingPath]) return Nil;
    Class type = NSClassFromString(@"AppsimMicrophoneRecorder");
    const char *image = type ? class_getImageName(type) : NULL;
    if (!image || strcmp(agent, image) || class_getSuperclass(type) != AVAudioRecorder.class ||
        !installed(object_getClass(AVAudioApplication.class), @selector(requestRecordPermissionWithCompletionHandler:)) ||
        !installed(object_getClass(AVAudioRecorder.class), @selector(alloc)) ||
        !installed(object_getClass(AVAudioRecorder.class), @selector(allocWithZone:)) ||
        !sessionAdapter(AVAudioSession.class)) return Nil;
    SEL methods[] = {@selector(initWithURL:settings:error:), @selector(record), @selector(stop),
        @selector(isRecording), @selector(setMeteringEnabled:), @selector(isMeteringEnabled),
        @selector(updateMeters), @selector(averagePowerForChannel:), @selector(peakPowerForChannel:),
        @selector(currentTime)};
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); ++i)
        if (!installed(type, methods[i])) return Nil;
    return type;
}

static AVAudioRecorder *newRecorder(NSURL *url, NSInteger channels) {
    Class adapter = recorderAdapter();
    if (!adapter) return nil;
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @48000,
        AVNumberOfChannelsKey: @(channels), AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO
    };
    AVAudioRecorder *raw = [AVAudioRecorder alloc];
    if (object_getClass(raw) != adapter) return nil;
    NSError *error = nil;
    AVAudioRecorder *recorder = [raw initWithURL:url settings:settings error:&error];
    return object_getClass(recorder) == adapter ? recorder : nil;
}

static NSURL *uniqueURL(NSString *suffix) {
    NSString *name = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:suffix];
    return [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:name];
}

static uint16_t word(const uint8_t *bytes) {
    return (uint16_t)(bytes[0] | (bytes[1] << 8));
}
static uint32_t size32(const uint8_t *bytes) {
    return word(bytes) | ((uint32_t)word(bytes + 2) << 16);
}

// Inspect the actual file independently of the recorder. The player only
// parses a bounded in-memory copy for duration. No audio is played.
static NSData *inspectWave(NSURL *url, NSUInteger *frames, NSUInteger *duration) {
    struct stat info = {0};
    if (lstat(url.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode) ||
        info.st_size < 44 || info.st_size > 48000 * 60 * 2 + 4096) return nil;
    NSData *file = [NSData dataWithContentsOfURL:url];
    if (file.length != info.st_size) return nil;
    const uint8_t *b = file.bytes;
    if (memcmp(b, "RIFF", 4) || size32(b + 4) != file.length - 8 || memcmp(b + 8, "WAVE", 4)) return nil;
    BOOL pcm = NO;
    NSRange samples = NSMakeRange(0, 0);
    for (NSUInteger pos = 12; pos + 8 <= file.length;) {
        const uint8_t *chunk = b + pos;
        NSUInteger count = size32(chunk + 4);
        if (count > file.length - pos - 8) return nil;
        if (!memcmp(chunk, "fmt ", 4)) {
            if (pcm || count < 16 || word(chunk + 8) != 1 || word(chunk + 10) != 1 ||
                size32(chunk + 12) != 48000 || size32(chunk + 16) != 96000 ||
                word(chunk + 20) != 2 || word(chunk + 22) != 16) return nil;
            pcm = YES;
        } else if (!memcmp(chunk, "data", 4)) {
            if (samples.length || !count || count % 2) return nil;
            samples = NSMakeRange(pos + 8, count);
        }
        pos += 8 + count + (count & 1);
    }
    if (!pcm || samples.length < 4800 || samples.length > 48000 * 60 * 2) return nil;
    int16_t low = 0, high = 0;
    for (NSUInteger i = samples.location; i < NSMaxRange(samples); i += 2) {
        int16_t sample = (int16_t)word(b + i);
        low = MIN(low, sample);
        high = MAX(high, sample);
    }
    if (low >= 0 || high <= 0) return nil;
    AVAudioPlayer *reader = [[AVAudioPlayer alloc] initWithData:file error:nil];
    NSTimeInterval seconds = reader.duration;
    *frames = samples.length / 2;
    if (!isfinite(seconds) || fabs(seconds - *frames / 48000.0) > .001) return nil;
    *duration = (NSUInteger)lround(seconds * 1000);
    return [file subdataWithRange:NSMakeRange(samples.location, 4800)];
}

static BOOL rejects(NSURL *url, NSInteger channels) {
    if (!recorderAdapter()) return NO;
    AVAudioRecorder *probe = newRecorder(url, channels);
    if (!probe || ![probe record]) return YES;
    [probe stop];
    return NO;
}

// Every probe, including its symlink target, belongs to this disposable
// instance. Never test a destination outside the instance's temporary folder.
static BOOL rejectsUnsafeDestinations(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *existing = uniqueURL(@"wav"), *link = uniqueURL(@"wav");
    NSURL *directory = uniqueURL(@"folder"), *other = uniqueURL(@"bin");
    NSURL *nested = [directory URLByAppendingPathComponent:@"nested.wav"];
    NSData *marker = [@"local marker" dataUsingEncoding:NSUTF8StringEncoding];
    if (![marker writeToURL:existing options:NSDataWritingWithoutOverwriting error:nil] ||
        ![files createSymbolicLinkAtURL:link withDestinationURL:existing error:nil] ||
        ![files createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:nil error:nil])
        return NO;
    for (NSURL *url in @[existing, link, nested, other])
        if (!rejects(url, 1)) return NO;
    return [[NSData dataWithContentsOfURL:existing] isEqual:marker] &&
        [[files destinationOfSymbolicLinkAtPath:link.path error:nil] isEqual:existing.path] &&
        ![files fileExistsAtPath:nested.path] && ![files fileExistsAtPath:other.path];
}

@interface MeterScreen : UIViewController
@end

@implementation MeterScreen {
    AVAudioSession *_session;
    AVAudioRecorder *_recorder;
    NSURL *_output;
    NSData *_firstSamples;
    NSTimer *_timer;
    UILabel *_title, *_authorization, *_status, *_metrics, *_details;
    UIView *_meter, *_fill;
    UIButton *_request, *_start, *_stop, *_invalid, *_unsafe;
    BOOL _available, _waiting, _granted, _valid, _repeat, _protected;
    NSUInteger _requests, _recordings, _saved, _frames, _duration, _time, _samples, _changes;
    float _power, _peak;
}

- (UILabel *)label:(NSString *)key size:(CGFloat)size {
    UILabel *item = [UILabel new];
    item.accessibilityIdentifier = key;
    item.font = [UIFont systemFontOfSize:size weight:UIFontWeightMedium];
    item.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:item];
    return item;
}

- (UIButton *)button:(NSString *)key title:(NSString *)title action:(SEL)action {
    UIButton *item = [UIButton buttonWithType:UIButtonTypeSystem];
    item.accessibilityIdentifier = key;
    item.configuration = UIButtonConfiguration.tintedButtonConfiguration;
    [item setTitle:title forState:UIControlStateNormal];
    [item addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:item];
    return item;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _title = [self label:nil size:26];
    _title.text = @"Synthetic input";
    _authorization = [self label:@"authorization" size:17];
    _authorization.textAlignment = NSTextAlignmentRight;
    _authorization.text = @"Pending";
    _status = [self label:@"status" size:21];
    _metrics = [self label:@"metrics" size:17];
    _details = [self label:nil size:16];
    _meter = [UIView new];
    _meter.backgroundColor = [UIColor colorWithRed:31/255.0 green:48/255.0 blue:79/255.0 alpha:1];
    _meter.accessibilityIdentifier = @"meter";
    _meter.accessibilityLabel = @"Input level";
    _meter.isAccessibilityElement = YES;
    _meter.layer.cornerRadius = 8;
    _meter.clipsToBounds = YES;
    [self.view addSubview:_meter];
    _fill = [UIView new];
    _fill.backgroundColor = [UIColor colorWithRed:20/255.0 green:175/255.0 blue:125/255.0 alpha:1];
    [_meter addSubview:_fill];
    _request = [self button:@"request" title:@"Request access" action:@selector(request)];
    _start = [self button:@"start" title:@"Start" action:@selector(start)];
    _stop = [self button:@"stop" title:@"Stop" action:@selector(stop)];
    _invalid = [self button:@"invalid" title:@"Check format" action:@selector(invalid)];
    _unsafe = [self button:@"unsafe" title:@"Check paths" action:@selector(unsafe)];
    _available = recorderAdapter() != Nil;
    _status.text = _available ? @"Idle" : @"Unavailable";
    _power = _peak = -160;
    [self refresh];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = CGRectInset(self.view.safeAreaLayoutGuide.layoutFrame, 24, 24);
    CGFloat x = area.origin.x, y = area.origin.y, width = area.size.width;
    CGFloat half = floor((width + 12) / 2);
    _title.frame = CGRectMake(x, y, width - 100, 42);
    _authorization.frame = CGRectMake(x + width - 100, y, 100, 42);
    _request.frame = CGRectMake(x, y + 64, width, 50);
    _status.frame = CGRectMake(x, y + 150, width, 32);
    _meter.frame = CGRectMake(x, y + 196, width, 38);
    _metrics.frame = CGRectMake(x, y + 250, width, 28);
    _details.frame = CGRectMake(x, y + 286, width, 28);
    _start.frame = CGRectMake(x, y + 340, half - 12, 50);
    _stop.frame = CGRectMake(x + half, y + 340, half - 12, 50);
    _invalid.frame = CGRectMake(x, y + 410, half - 12, 50);
    _unsafe.frame = CGRectMake(x + half, y + 410, half - 12, 50);
    [self refresh];
}

- (void)refresh {
    BOOL busy = _recorder != nil;
    _request.enabled = _available && !_waiting && !busy;
    _start.enabled = _request.enabled && _requests > 0;
    _stop.enabled = busy;
    _invalid.enabled = _unsafe.enabled = _request.enabled && _granted;
    CGFloat level = busy && _samples ? MAX(0, MIN(1, (_power + 60) / 60)) : 0;
    CGSize size = _meter.bounds.size;
    _fill.frame = CGRectMake(0, 0, floor(size.width * level), size.height);
    _meter.accessibilityValue = [NSString stringWithFormat:@"%.1f dB", _power];
    _metrics.text = [NSString stringWithFormat:@"%.1f dB   ·   Peak %.1f dB   ·   %lu ms",
        _power, _peak, (unsigned long)_time];
    _details.text = [NSString stringWithFormat:@"Saved %lu   ·   %lu frames   ·   %lu ms",
        (unsigned long)_saved, (unsigned long)_frames, (unsigned long)_duration];
    BOOL published = _output && [NSFileManager.defaultManager fileExistsAtPath:_output.path];
    NSDictionary *state = @{
        @"requests": @(_requests), @"recordings": @(_recordings), @"saved": @(_saved),
        @"frames": @(_frames), @"duration_ms": @(_duration), @"time_ms": @(_time),
        @"power": @(_power), @"peak": @(_peak), @"samples": @(_samples), @"changes": @(_changes),
        @"published": @(published), @"valid": @(_valid), @"repeated": @(_repeat), @"protected": @(_protected)
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingSortedKeys error:nil];
    _metrics.accessibilityValue = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

- (void)request {
    if (!recorderAdapter() || _waiting || _recorder) return;
    _waiting = YES;
    [self refresh];
    [AVAudioApplication requestRecordPermissionWithCompletionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_requests++;
            self->_waiting = NO;
            self->_granted = granted;
            self->_authorization.text = granted ? @"Granted" : @"Denied";
            self->_status.text = @"Idle";
            [self refresh];
        });
    }];
}

- (BOOL)configureSession {
    if (!recorderAdapter()) return NO;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if (!sessionAdapter(object_getClass(session))) return NO;
    NSError *error = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault
                      options:AVAudioSessionCategoryOptionDefaultToSpeaker error:&error] ||
        ![session setActive:YES error:&error]) return NO;
    _session = session;
    return YES;
}

- (void)closeSession {
    if (_session && sessionAdapter(object_getClass(_session))) [_session setActive:NO error:nil];
    _session = nil;
}

- (void)invalid {
    if (!_granted || _recorder || ![self configureSession]) return;
    NSURL *url = uniqueURL(@"wav");
    BOOL rejected = rejects(url, 2) && ![NSFileManager.defaultManager fileExistsAtPath:url.path];
    _status.text = rejected ? @"Invalid format rejected" : @"Unexpected format";
    [self closeSession];
    [self refresh];
}

- (void)unsafe {
    if (!_granted || _recorder || ![self configureSession]) return;
    _protected = rejectsUnsafeDestinations();
    _status.text = _protected ? @"Unsafe paths rejected" : @"Unexpected destination";
    [self closeSession];
    [self refresh];
}

- (void)start {
    if (!recorderAdapter() || !_requests || _waiting || _recorder) return;
    _frames = _duration = _samples = _changes = _time = 0;
    _power = _peak = -160;
    _valid = _repeat = NO;
    _output = uniqueURL(@"wav");
    // A denied request may only probe rejection on the verified adapter.
    if (!_granted) {
        _status.text = rejects(_output, 1) ? @"Rejected" : @"Unexpected recording";
        [self refresh];
        return;
    }
    if (![self configureSession]) {
        _status.text = @"Session failed";
        [self refresh];
        return;
    }
    _recorder = newRecorder(_output, 1);
    _recorder.meteringEnabled = YES;
    if (!_recorder.meteringEnabled || ![_recorder record] || !_recorder.isRecording) {
        _recorder = nil;
        [self closeSession];
        _status.text = @"Rejected";
        [self refresh];
        return;
    }
    _recordings++;
    _status.text = @"Recording";
    _timer = [NSTimer scheduledTimerWithTimeInterval:.06 target:self selector:@selector(tick:)
                                            userInfo:nil repeats:YES];
    [self refresh];
}

- (void)stop {
    if (!_recorder || object_getClass(_recorder) != recorderAdapter()) return;
    [_timer invalidate];
    _timer = nil;
    BOOL ended = !_recorder.isRecording;
    // A stop after revocation must never publish a partial file.
    [_recorder stop];
    _recorder = nil;
    [self closeSession];
    _power = _peak = -160;
    // The duration limit can also end a recording before the next timer
    // tick. A completed file must still pass the same independent checks.
    if (ended && ![NSFileManager.defaultManager fileExistsAtPath:_output.path]) {
        _status.text = @"Interrupted";
        _granted = NO;
        _authorization.text = @"Pending";
    } else {
        NSData *prefix = inspectWave(_output, &_frames, &_duration);
        _valid = prefix != nil;
        _status.text = _valid ? @"Saved" : @"Invalid output";
        if (_valid) {
            _saved++;
            _repeat = [_firstSamples isEqual:prefix];
            if (!_firstSamples) _firstSamples = prefix;
        }
    }
    [self refresh];
}

- (void)tick:(NSTimer *)timer {
    if (!_recorder || object_getClass(_recorder) != recorderAdapter()) {
        [timer invalidate];
        _status.text = @"Unavailable";
        return;
    }
    if (!_recorder.isRecording) {
        [self stop];
        return;
    }
    [_recorder updateMeters];
    float power = [_recorder averagePowerForChannel:0];
    float peak = [_recorder peakPowerForChannel:0];
    double seconds = _recorder.currentTime;
    if (!isfinite(power) || !isfinite(peak) || !isfinite(seconds) || seconds < 0 || seconds > 60) {
        _status.text = @"Invalid meter";
        return;
    }
    if (_samples && fabsf(_power - power) > .1f) _changes++;
    _samples++;
    _power = power;
    _peak = peak;
    _time = (NSUInteger)lround(seconds * 1000);
    [self refresh];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [MeterScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface MeterApp : UIResponder <UIApplicationDelegate>
@end
@implementation MeterApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(MeterApp.class));
    }
}
