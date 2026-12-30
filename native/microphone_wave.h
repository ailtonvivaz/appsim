#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// All timeline operations run under the recorder gate.
BOOL appsim_wave_source(NSString *source, NSData * _Nullable wav, BOOL repeat, uint32_t frames);
void appsim_wave_reset(void);
NSDictionary *appsim_wave_status(void);
BOOL appsim_wave_publish_rate(NSURL *url, uint32_t frames, uint32_t rate);
FOUNDATION_EXPORT BOOL appsim_microphone_wave_install(void);
FOUNDATION_EXPORT BOOL appsim_microphone_url(NSURL *url);
FOUNDATION_EXPORT BOOL appsim_microphone_publish(NSURL *url, uint32_t frames);
FOUNDATION_EXPORT BOOL appsim_microphone_delete(NSURL *url);
FOUNDATION_EXPORT void appsim_microphone_meter(uint32_t frames, float *average, float *peak);

NS_ASSUME_NONNULL_END
