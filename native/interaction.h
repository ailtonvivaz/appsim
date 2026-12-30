#pragma once

#import <Foundation/Foundation.h>

// Call on the main queue. Each pointer phase completes independently so
// observations remain available while a contact is down. Other gestures
// hold the caller's single pending slot through their final UI event.
BOOL appsim_interact(NSDictionary *request, NSDictionary *(*surface)(void),
                     void (^completion)(NSDictionary *reply));

// Main queue only. End an active pointer with cancellation before changing
// lifecycle state or orientation. Safe to call when there is no pointer.
void appsim_pointer_cancel(void);
