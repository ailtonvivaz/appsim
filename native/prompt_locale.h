#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Translate only the system-owned copy of a simulated permission prompt.
NSDictionary *appsim_prompt_localize(NSDictionary *original, NSString *permission, NSString *name);

NS_ASSUME_NONNULL_END
