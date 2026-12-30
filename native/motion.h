#pragma once

#import <Foundation/Foundation.h>

// Install only for an explicitly opted-in offline app, before app launch.
// A failed install must abort launch rather than allow a partial adapter.
BOOL appsim_motion_install(void);

// Main queue. Unknown commands return nil.
NSDictionary *appsim_motion_command(NSDictionary *request);
