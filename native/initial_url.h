#pragma once

#import <UIKit/UIKit.h>

// Shared validation and construction for initial and subsequent URL delivery.
FOUNDATION_EXPORT UIOpenURLContext *_Nullable appsim_open_context(NSString *_Nonnull text);

// Install once on the main thread, before UIApplicationMain. A launch without
// an initial URL omits installation entirely. Signal installation failure with
// exit code 78, also used for a failed connection after installation.
FOUNDATION_EXPORT BOOL appsim_initial_url_install(NSData *_Nonnull bytes);
FOUNDATION_EXPORT BOOL appsim_initial_url_ready(void);
