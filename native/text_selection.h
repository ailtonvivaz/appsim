#pragma once

#import "phone_keyboard.h"

// Main thread only. Keep the fixed end of successive Shift-arrow selections
// until an edit, a focus change or another selection operation intervenes.
NSString *appsim_move_selection(id<UIKeyInput> field, NSString *key, AppsimEditGuard current);
void appsim_forget_selection(void);

// Shared by arrow keys and the virtual spacebar's cursor gesture.
UITextPosition *appsim_selection_edge(id<UITextInput> input, UITextRange *range,
                                       UITextLayoutDirection direction);
UITextPosition *appsim_adjacent_character(id<UITextInput> input, UITextPosition *origin,
                                           UITextLayoutDirection direction);
