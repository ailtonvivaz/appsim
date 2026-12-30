#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// The control channel installs the hooks on the main queue and retries at
// scene connection. The desktop classes may not exist at process startup.
void hookWindow(void);
void phoneSize(void);

// Capture, accessibility and input use the same back-to-front window order.
// Reuse the actual UIWindow instances so the surface can detect replacement.
NSArray<UIWindow *> *agent_windows(void);
UIWindow * _Nullable agent_window(CGPoint point);

static inline NSArray<UIWindow *> *windows(void) {
    return agent_windows();
}

UIImage * _Nullable shot_image(double scale);
NSString * _Nullable look_set(NSString *key, NSString *value);

NS_ASSUME_NONNULL_END
