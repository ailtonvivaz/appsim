#pragma once

#import <Foundation/Foundation.h>

typedef void (*AppsimLocationHook)(NSString *type, NSString *selector, BOOL classMethod, id block);

FOUNDATION_EXPORT void appsim_location_install(AppsimLocationHook hook);
// This process-local switch is independent of the stored app permission.
FOUNDATION_EXPORT BOOL appsim_location_services_enabled(void);
// Main-queue transitions. Changing permission never counts as a new fix.
FOUNDATION_EXPORT void appsim_location_changed(void);
FOUNDATION_EXPORT BOOL appsim_location_enable(BOOL enabled);
FOUNDATION_EXPORT BOOL appsim_location_set(double latitude, double longitude);
