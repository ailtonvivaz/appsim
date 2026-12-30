#pragma once

#import <Foundation/Foundation.h>

// Call once, only for an opted-in generation, after the launcher has moved
// its private channels away from descriptors 1 and 2. Levels in ascending
// order are debug, info, warning, error and fault. NO means capture failed.
// Without installation there are no pipes, reader thread or event buffer.
//
// Only this process's stdout and stderr are observed. There is no OSLog
// reader. A sample can mirror a public event as one LF-terminated ASCII line
// "APPSIM <level> <code>" (CRLF also accepted). The only public codes are
// ready, action, warning, failure and sample. Other text is always redacted.
// An explicit level survives an unknown code. Untagged lines infer info on
// stdout and error on stderr. Empty and unterminated lines are ignored.
//
// Coverage is partial. Output buffered by the app may arrive late or never.
// Writes are nonblocking and can fail or be short under pressure. Bytes lost
// before reaching a pipe cannot be counted. There is no lossless ordering
// across streams. The reader never waits for a client and never writes a file.
BOOL appsim_console_install(NSString *level);

// Non-consuming, generation-local page after an exclusive cursor. Invalid
// limits outside 1...64 yield invalid_request. Disabled capture is unsupported.
// The ring holds 256 entries for up to 60 seconds. IDs start at 1. oldest is
// zero on an empty ring. next stays at after for an empty page. more reports
// whether the snapshot contains additional entries. partial is always true.
// overwritten and expired are cumulative counts of evicted entries, including
// those already read. elapsed_ms is relative to installation. truncated flags
// a line longer than 1024 bytes. Retention ends with the process.
NSDictionary *appsim_console_read(uint64_t after, NSUInteger limit);
