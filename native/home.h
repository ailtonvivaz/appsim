#pragma once

#import <UIKit/UIKit.h>

// Engine surface. No view, window or accessibility object is installed in the app.
// All functions run on main except the atomic version and the video image lookup.
void appsim_home_sync(UIWindow *window);
uint64_t appsim_home_version(void); // Zero while foregrounded.
UIImage *appsim_home_image(double scale, uint64_t version);
NSDictionary *appsim_home_tree(NSDictionary *geometry, BOOL inspect, CGPoint point);
NSDictionary *appsim_home_input(NSDictionary *request, NSDictionary *geometry);
void appsim_home_cancel(void);
