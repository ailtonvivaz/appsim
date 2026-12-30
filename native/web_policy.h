#pragma once
#import <Foundation/Foundation.h>

// Only for offline launches with an explicitly authorized local TCP port.
BOOL appsim_web_limit(const char *port);
