#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Main thread only. The selected modes live for one app process.
BOOL appsim_reduce_motion(void);
typedef NS_ENUM(NSUInteger, AppsimPreferenceGroup) {
    AppsimDisplaySettings, AppsimAccessibilityStatus
};

BOOL appsim_preference_set(AppsimPreferenceGroup group, NSString *name, NSString *value);
NSDictionary<NSString *, NSDictionary *> *appsim_preferences(AppsimPreferenceGroup group);

NS_ASSUME_NONNULL_END
