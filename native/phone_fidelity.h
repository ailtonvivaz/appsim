#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Install once, before the app starts querying its display and creating scenes.
void appsim_phone_install(void);

/// Select once before installing screen getters. The selected profile is
/// immutable for this process, including across rotations.
void appsim_select_display_profile(void);
CGFloat appsim_profile_scale(void);
UIUserInterfaceIdiom appsim_profile_idiom(void);

/// Called once when SwiftUI's UIKit classes are available.
void appsim_phone_install_rows(void);
void appsim_phone_install_actions(void);

/// Scene and device use opposite names for the same landscape position.
UIInterfaceOrientation appsim_interface_orientation(void);
UIInterfaceOrientation appsim_landscape_interface(void);
UIDeviceOrientation appsim_landscape_device(void);

/// Main thread only. Propagate a profile change before the next request.
BOOL appsim_phone_set_text_size(UIWindowScene * _Nullable scene, NSString *size);

/// Main thread only. Report observed layout, without capturing any application text.
NSDictionary<NSString *, id> *appsim_phone_visual(UIWindow *window);

NS_ASSUME_NONNULL_END
