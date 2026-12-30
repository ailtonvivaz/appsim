#pragma once

#import <Foundation/Foundation.h>

// Install once in an opted-in, offline app process. Commands run on the
// main queue. The control channel supplies the sequence on each response.
FOUNDATION_EXPORT BOOL appsim_regional_clock_install(void);
// Main queue only, empty when the adapter was not requested.
FOUNDATION_EXPORT NSString *_Nullable appsim_regional_clock_status_time(void);
FOUNDATION_EXPORT NSDictionary *_Nullable appsim_regional_clock_command(NSDictionary *_Nonnull request);
