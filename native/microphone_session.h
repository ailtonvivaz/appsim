#pragma once

#import <Foundation/Foundation.h>

// Install before app startup, only in an explicitly opted-in process.
// A failed installation must prevent that process from running the app.
FOUNDATION_EXPORT BOOL appsim_microphone_session_install(void);

BOOL appsim_microphone_session_source(NSString *_Nonnull source, NSData *_Nullable data, BOOL repeat);

// Per-process snapshot. Never exposes audio, file URLs or permission details.
FOUNDATION_EXPORT NSDictionary *_Nonnull appsim_microphone_session_status(void);

// Cancel pending recording on revocation or reset, outside the permission lock.
FOUNDATION_EXPORT void appsim_microphone_permission_changed(void);
