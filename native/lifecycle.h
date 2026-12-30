#pragma once

#import <Foundation/Foundation.h>

BOOL appsim_background(void);

// Called on the main queue after surface and deadline validation.
// A nil response leaves the command for the next control handler.
FOUNDATION_EXPORT NSDictionary *_Nullable appsim_lifecycle(NSDictionary *_Nonnull request);
