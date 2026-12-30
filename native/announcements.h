#pragma once

#import <Foundation/Foundation.h>

// Only an opted-in generation installs storage and the expiry timer. Observe
// application posts, which do not imply delivery to assistive technology.
BOOL appsim_announcements_install(void);

// Non-consuming snapshot after an exclusive generation-local cursor. The
// control reader can call this without waiting for UIKit. Limits are 1...16.
NSDictionary *appsim_announcements_read(uint64_t after, NSUInteger limit);
