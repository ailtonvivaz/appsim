#pragma once

#import <Foundation/Foundation.h>

// A failed load clears all grants and disables mutations until a successful load.
FOUNDATION_EXPORT BOOL appsim_permissions_load(void);
// Immutable protocol values for every service, plus "*" for the next-request policy.
FOUNDATION_EXPORT NSDictionary<NSString *, NSString *> *appsim_permissions_current(void);
FOUNDATION_EXPORT BOOL appsim_permissions_change(NSString *name, NSString *value);
// Register the in-process recorder's cancel hook during startup.
FOUNDATION_EXPORT void appsim_microphone_on_revoke(void (*cancel)(void));
FOUNDATION_EXPORT void appsim_motion_on_revoke(void (*cancel)(void));
FOUNDATION_EXPORT void appsim_notifications_on_revoke(void (*cancel)(void));
// The grant must remain current through the recorder's final atomic rename.
FOUNDATION_EXPORT BOOL appsim_while_microphone_granted(BOOL (^operation)(void));
FOUNDATION_EXPORT NSArray<NSString *> *appsim_permission_names(void);
FOUNDATION_EXPORT BOOL appsim_permission_valid(NSString *name, NSString *value);
