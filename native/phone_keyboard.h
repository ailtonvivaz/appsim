#pragma once

#import <UIKit/UIKit.h>

// The shared keyboard helper computes the current occlusion in points.
// The frame is zero when the simulated keyboard is hidden.
CGRect keyboard_frame(void);
// The actual overlay attached to the active editor's window, if present.
UIView *appsim_keyboard_overlay(UIWindow *window);
// Post exactly one will-change event and retain a visible editor if a
// bottom-inset handler clipped it underneath an automatic top inset.
void appsim_keyboard_post_frame(NSNotification *change);
void appsim_keyboard_notify_layout(UIWindow *window, NSNotification *change);
// Returns NO while a phone window is still resizing to the requested profile.
BOOL appsim_keyboard_sync_window(UIWindow *window);

// Called on the main thread when a text field or text view starts editing.
UIView *appsim_keyboard(UIResponder *field);

// Run on the main thread. The command and touch keyboard share editing
// behavior. A nil result means UIKit received the key, including a veto.
typedef BOOL (^AppsimEditGuard)(void);
BOOL appsim_valid_replacement(NSString *text, NSUInteger limit);
BOOL appsim_key_valid(NSString *key);
NSString *appsim_clipboard_key(id<UIKeyInput> field, NSString *key, AppsimEditGuard current);
NSString *appsim_keyboard_commit(id<UIKeyInput> field, NSString *replacement, AppsimEditGuard current);
NSString *appsim_edit_key(id<UIKeyInput> field, NSString *key, AppsimEditGuard current);
BOOL appsim_keyboard_repeat_delete(UIView<UITextInput> *field, AppsimEditGuard current);
void appsim_keyboard_did_edit(id<UIKeyInput> field);
