#pragma once

#import <Foundation/Foundation.h>

// Localized sheet support is supplied by the platform prompt adapter.
extern NSString *ask_reason(NSString *key, NSString *kind);

FOUNDATION_EXPORT void appsim_request_permission(NSString *key, NSString *kind,
                                                  void (^completion)(void));
FOUNDATION_EXPORT BOOL appsim_answer_permission(NSString *key, NSString *choice);
FOUNDATION_EXPORT NSArray<NSString *> *appsim_pending_permissions(void);
