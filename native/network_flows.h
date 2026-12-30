#pragma once
#import <Foundation/Foundation.h>

// Capture can run without a selected port. Only the proxy requires a
// restricted loopback endpoint. Neither option changes host settings.
BOOL appsim_network_install(uint16_t port, BOOL capture, BOOL proxy);
NSDictionary *appsim_network_command(NSDictionary *request);

// Reuse the traffic observer's once-per-task lifecycle and monotonic clock.
void appsim_network_start(NSURLSessionTask *task, uint64_t start);
void appsim_network_finish(NSURLSessionTask *task, uint64_t start);
