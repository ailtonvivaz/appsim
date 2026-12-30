#pragma once

#import <Foundation/Foundation.h>

// Install before the app starts, only for an explicitly opted-in offline run.
FOUNDATION_EXPORT BOOL appsim_audio_output_install(void);

// Invoke on the control worker. An unrelated command returns nil.
FOUNDATION_EXPORT NSDictionary *_Nullable appsim_audio_output_command(NSDictionary *_Nonnull request);
