#pragma once
#import <Foundation/Foundation.h>

// Only for an explicitly opted-in offline launch. Fail launch if any
// required constructor or authorization entry point cannot be replaced.
FOUNDATION_EXPORT BOOL appsim_bluetooth_install(void);
FOUNDATION_EXPORT NSDictionary *_Nullable appsim_bluetooth_command(NSDictionary *_Nonnull request);
