#pragma once

#import <UIKit/UIKit.h>

@class WKWebView;

NS_ASSUME_NONNULL_BEGIN

// A single UI turn. Web content uses a separate, asynchronous reader.
@interface AppsimAccessibility : NSObject
@property(nonatomic, readonly) NSArray<NSDictionary *> *nodes;
// A nonempty list requires the web reader. Its merged tree and hit stay partial.
@property(nonatomic, readonly) NSArray<WKWebView *> *webViews;
@property(nonatomic, readonly) BOOL partial;
// A live scroll may absorb the next touch even if every frame is unchanged.
@property(nonatomic, readonly) BOOL scrolling;
// Model frames may already be final while UIKit animates another surface.
@property(nonatomic, readonly) BOOL transitioning;
// Nil for a plain tree. Only exact and grouped carry a zero-based leaf index
// in nodes. Ambiguous, none and partial carry no additional node information.
@property(nonatomic, readonly, nullable) NSDictionary *hit;
+ (instancetype)readWindows:(NSArray<UIWindow *> *)windows
                 containers:(BOOL)containers
                   deadline:(uint64_t)deadline;
+ (instancetype)readWindows:(NSArray<UIWindow *> *)windows
                 containers:(BOOL)containers
                   deadline:(uint64_t)deadline
                      point:(CGPoint)point;
// Resolve only within this UI turn, from a complete point query. Recheck
// the hit and the observed projection before dispatching either callback.
- (nullable NSObject *)adjustableTarget:(NSString *)token inWindows:(NSArray<UIWindow *> *)windows;
@end

NS_ASSUME_NONNULL_END
