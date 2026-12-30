#pragma once
#import <Foundation/Foundation.h>

// Startup happens before control worker creation. The published selection
// is immutable for the lifetime of this app process.
BOOL appsim_tools_install(uint16_t loopbackPort);
NSDictionary *appsim_tools_installed(void);
NSDictionary *appsim_tools_ui(NSDictionary *request);
NSDictionary *appsim_tools_worker(NSDictionary *request);
