#pragma once

#import <Foundation/Foundation.h>

// Install once before app startup, only with a matching offline loopback
// grant. An app with no compatible React Native runtime is still launchable.
BOOL appsim_metro_install(uint16_t port);

// Both observation and dispatch run on the UI queue.
NSDictionary *appsim_metro_command(NSDictionary *request);
