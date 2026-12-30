#pragma once

#import <Foundation/Foundation.h>

// Install only at startup for an opted-in offline app. Commands run on the
// main queue. Unknown commands fall through to the next control handler.
FOUNDATION_EXPORT BOOL appsim_user_notifications_install(void);
FOUNDATION_EXPORT NSDictionary *_Nullable appsim_user_notifications_command(NSDictionary *_Nonnull request);
