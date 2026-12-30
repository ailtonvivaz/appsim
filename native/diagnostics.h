#pragma once

#import <Foundation/Foundation.h>

// Once per opted-in process. Records only enum-valued events. Raw console
// output, notification payloads, exception text and paths never enter the ring.
BOOL appsim_diagnostics_install(void);

// Call on the control worker, including while the main queue is blocked.
// Returns nil for an unrelated command. The control loop adds the sequence.
NSDictionary *appsim_diagnostics_command(NSDictionary *request);
