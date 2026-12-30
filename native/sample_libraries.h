#pragma once

#import <Foundation/Foundation.h>

// Install once, before app startup, only for an explicitly opted-in offline launch.
FOUNDATION_EXPORT BOOL appsim_sample_libraries_install(void);
FOUNDATION_EXPORT NSDictionary *appsim_sample_libraries_command(NSDictionary *request);
