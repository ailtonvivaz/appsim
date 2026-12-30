#pragma once

#import <Foundation/Foundation.h>
@class UIPasteboard;

FOUNDATION_EXPORT const NSUInteger AppsimClipboardLimit;
// Never returns a host-backed board, even if another adapter changes the factory.
FOUNDATION_EXPORT UIPasteboard *_Nullable appsim_local_board(void);

// Called on the main queue after the control channel has checked the deadline
// and found a surface. A nil response delegates to the other command handlers.
FOUNDATION_EXPORT NSDictionary *_Nullable appsim_simulation(NSDictionary *_Nonnull request,
                                                            NSDictionary *_Nonnull geometry);

// Writes only to a verified board owned by this app process.
FOUNDATION_EXPORT BOOL appsim_copy_share_items(NSArray<NSDictionary *> *_Nonnull items);
