#import <AVFAudio/AVFAudio.h>
#import <UIKit/UIKit.h>
#import <stdatomic.h>

// A 1 kHz test signal rendered entirely into memory. Every path requires
// manual rendering before a node can run. There is no hardware fallback.
enum { Frames = 960, Rate = 48000, Blocks = 168 };

@interface OutputScreen : UIViewController
@end

@implementation OutputScreen {
    AVAudioEngine *_engine;
    AVAudioPlayerNode *_player;
    AVAudioPCMBuffer *_buffer;
    AVAudioEngineManualRenderingBlock _pull;
    NSTimer *_timer;
    UILabel *_status, *_progress;
    UIProgressView *_meter;
    NSUInteger _ticks;
    _Atomic unsigned _taps;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *heading = [UILabel new];
    heading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    heading.text = @"Silent audio output";
    _status = [UILabel new];
    _status.accessibilityIdentifier = @"audio-status";
    _status.text = @"Ready";
    _progress = [UILabel new];
    _progress.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightRegular];
    _progress.accessibilityIdentifier = @"audio-progress";
    _progress.text = @"0 frames";
    _meter = [UIProgressView new];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[heading, _status, _progress, _meter]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 18;
    NSArray *ids = @[@"audio-start", @"audio-pull", @"audio-app-tap", @"audio-late-tap"];
    NSArray *titles = @[@"Render final mix", @"Pull mixer output", @"Keep app tap", @"Install app tap"];
    for (NSUInteger i = 0; i < ids.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = i;
        button.accessibilityIdentifier = ids[i];
        [button setTitle:titles[i] forState:UIControlStateNormal];
        [button addTarget:self action:@selector(start:) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:button];
    }
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:28],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-28],
    ]];
}

- (void)finish:(NSString *)label {
    [_timer invalidate];
    _timer = nil;
    [_player stop];
    [_engine stop];
    _pull = nil;
    _buffer = nil;
    _player = nil;
    _engine = nil;
    _status.text = label;
}

- (void)observe:(AVAudioMixerNode *)mixer {
    __weak OutputScreen *owner = self;
    [mixer installTapOnBus:0 bufferSize:Frames format:nil block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        OutputScreen *screen = owner;
        if (screen && buffer.frameLength) screen->_taps++;
    }];
}

- (void)start:(UIButton *)sender {
    if (_engine) return;
    _ticks = 0;
    _taps = 0;
    _meter.progress = 0;
    _status.text = @"Rendering";
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:Rate channels:1];
    AVAudioEngineManualRenderingMode mode = sender.tag ? AVAudioEngineManualRenderingModeRealtime :
                                                         AVAudioEngineManualRenderingModeOffline;
    NSError *error = nil;
    _engine = [AVAudioEngine new];
    if (![_engine enableManualRenderingMode:mode format:format maximumFrameCount:Frames error:&error] ||
        !_engine.isInManualRenderingMode || _engine.manualRenderingMode != mode) {
        [self finish:@"Manual mode unavailable"];
        return;
    }
    _player = [AVAudioPlayerNode new];
    [_engine attachNode:_player];
    AVAudioMixerNode *mixer = _engine.mainMixerNode;
    [_engine connect:_player to:mixer format:format];
    AVAudioPCMBuffer *source = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:Frames];
    source.frameLength = Frames;
    for (unsigned i = 0; i < Frames; i++) source.floatChannelData[0][i] = .25f * sin(2 * M_PI * i / 48);
    _player.volume = .5f; // The post-mix signal peaks near 4096 in signed PCM16.
    _buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:Frames];
    if (sender.tag == 2) [self observe:mixer];
    if (!_engine.isInManualRenderingMode || ![_engine startAndReturnError:&error] ||
        !_engine.isInManualRenderingMode || _engine.manualRenderingMode != mode) {
        [self finish:@"Engine unavailable"];
        return;
    }
    if (sender.tag == 3) [self observe:mixer];
    if (sender.tag) _pull = _engine.manualRenderingBlock;
    [_player scheduleBuffer:source atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    [_player play];
    _timer = [NSTimer scheduledTimerWithTimeInterval:.020 target:self selector:@selector(tick:)
                                             userInfo:nil repeats:YES];
}

- (void)tick:(NSTimer *)timer {
    if (!_engine.isInManualRenderingMode || !_engine.isRunning) {
        [self finish:@"Stopped"];
        return;
    }
    AVAudioEngineManualRenderingStatus result;
    if (_pull) {
        _buffer.frameLength = Frames;
        OSStatus code = 0;
        result = _pull(Frames, _buffer.mutableAudioBufferList, &code);
    } else {
        NSError *error = nil;
        result = [_engine renderOffline:Frames toBuffer:_buffer error:&error];
    }
    if (result != AVAudioEngineManualRenderingStatusSuccess || _buffer.frameLength != Frames) {
        [self finish:@"Render failed"];
        return;
    }
    _ticks++;
    _meter.progress = (float)_ticks / Blocks;
    _progress.text = [NSString stringWithFormat:@"%lu frames · %u taps",
                      (unsigned long)(_ticks * Frames), atomic_load(&_taps)];
    if (_ticks == Blocks) [self finish:@"Finished"];
}
@end

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [OutputScreen new];
    [self.window makeKeyAndVisible];
}
@end

@interface OutputApp : UIResponder <UIApplicationDelegate>
@end
@implementation OutputApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(OutputApp.class));
    }
}
