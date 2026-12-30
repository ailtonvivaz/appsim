#pragma once

#import <Foundation/Foundation.h>

// Install once, before app code, only for an explicitly opted-in offline run.
FOUNDATION_EXPORT BOOL appsim_biometrics_install(void);
FOUNDATION_EXPORT NSDictionary *_Nullable appsim_biometrics_command(NSDictionary *_Nonnull request);
