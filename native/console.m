#import "console.h"
#import <os/lock.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { Capacity = 256, PageSize = 64, RetentionMS = 60000, LineLimit = 1024 };
enum { Output, Diagnostic, StreamCount };
enum { Debug, Info, Warning, Error, Fault, LevelCount };
static const char *const levels[LevelCount] = {"debug", "info", "warning", "error", "fault"};
static const char *const codes[] = {"ready", "action", "warning", "failure", "sample"};
enum { CodeCount = sizeof codes / sizeof *codes, Redacted = CodeCount };
_Static_assert(LevelCount < 32 && CodeCount < 32, "console token masks must fit in an unsigned int");

typedef struct {
    uint64_t id, elapsed;
    uint8_t stream, level, code;
    bool inferred, truncated;
} Entry;

typedef struct {
    int readers[StreamCount];
    uint8_t minimum;
    uint64_t start, newest, overwritten, expired;
    size_t count;
    Entry entries[Capacity];
} Console;

_Static_assert(sizeof(Console) <= 64 * 1024, "console storage budget");
static os_unfair_lock ringLock = OS_UNFAIR_LOCK_INIT;
static Console *installed;

static uint64_t nowMS(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / NSEC_PER_MSEC;
}

// Called under ringLock. Wake the idle reader only when an entry expires.
static int expire(Console *console, uint64_t elapsed) {
    while (console->count) {
        Entry *oldest = &console->entries[(console->newest - console->count) % Capacity];
        uint64_t age = elapsed - oldest->elapsed;
        if (age < RetentionMS) return (int)(RetentionMS - age);
        *oldest = (Entry){0};
        console->count--;
        console->expired++;
    }
    return -1;
}

// Across reads, retain only positions in a closed vocabulary. Even an
// incomplete line cannot leave a prefix of application text in this state.
typedef struct {
    enum { Prefix, Severity, Code, Other } field;
    unsigned candidates;
    uint16_t length;
    uint8_t offset, explicitLevel;
    bool carriageReturn;
} Line;

static int completeToken(const Line *line, const char *const *tokens, int count) {
    for (int i = 0; i < count; ++i)
        if ((line->candidates & (1u << i)) && !tokens[i][line->offset]) return i;
    return -1;
}

static void advance(Line *line, uint8_t byte) {
    static const char prefix[] = "APPSIM ";
    if (line->length <= LineLimit) line->length++;
    if (line->field == Other) return;
    if (line->field == Prefix) {
        if (byte != prefix[line->offset]) {
            line->field = Other;
        } else if (++line->offset == sizeof prefix - 1) {
            line->field = Severity;
            line->candidates = (1u << LevelCount) - 1;
            line->offset = 0;
        }
        return;
    }
    if (line->field == Severity && byte == ' ') {
        int level = completeToken(line, levels, LevelCount);
        if (level < 0) {
            line->field = Other;
            return;
        }
        line->explicitLevel = (uint8_t)(level + 1);
        line->field = Code;
        line->candidates = (1u << CodeCount) - 1;
        line->offset = 0;
        return;
    }
    const char *const *tokens = line->field == Severity ? levels : codes;
    int count = line->field == Severity ? LevelCount : CodeCount;
    for (int i = 0; i < count; ++i) {
        if (!(line->candidates & (1u << i))) continue;
        char expected = tokens[i][line->offset];
        if (!expected || expected != byte) line->candidates &= ~(1u << i);
    }
    if (!line->candidates) line->field = Other;
    else line->offset++;
}

static void record(Console *console, uint8_t stream, const Line *line) {
    uint8_t level = line->explicitLevel ? line->explicitLevel - 1 : (stream == Output ? Info : Error);
    if (!line->length || level < console->minimum) return;
    int token = line->field == Code ? completeToken(line, codes, CodeCount) : -1;
    Entry entry = {
        .stream = stream, .level = level, .code = token < 0 ? Redacted : (uint8_t)token,
        .inferred = !line->explicitLevel, .truncated = line->length > LineLimit,
    };
    os_unfair_lock_lock(&ringLock);
    entry.elapsed = nowMS() - console->start;
    expire(console, entry.elapsed);
    if (console->count == Capacity) console->overwritten++;
    else console->count++;
    entry.id = ++console->newest;
    console->entries[(entry.id - 1) % Capacity] = entry;
    os_unfair_lock_unlock(&ringLock);
}

static void consume(Console *console, uint8_t stream, Line *line, const uint8_t *bytes, size_t size) {
    for (size_t i = 0; i < size; ++i) {
        if (bytes[i] == '\n') {
            record(console, stream, line);
            *line = (Line){0};
            continue;
        }
        if (line->carriageReturn) advance(line, '\r');
        line->carriageReturn = bytes[i] == '\r';
        if (!line->carriageReturn) advance(line, bytes[i]);
    }
}

static void *drain(void *context) {
    Console *console = context;
    struct pollfd fds[StreamCount] = {0};
    Line lines[StreamCount] = {0};
    uint8_t bytes[4096];
    for (int i = 0; i < StreamCount; ++i)
        fds[i] = (struct pollfd){.fd = console->readers[i], .events = POLLIN};
    for (;;) {
        os_unfair_lock_lock(&ringLock);
        int wait = expire(console, nowMS() - console->start);
        os_unfair_lock_unlock(&ringLock);
        if (fds[Output].fd < 0 && fds[Diagnostic].fd < 0 && wait < 0) break;
        if (poll(fds, StreamCount, wait) < 0) {
            if (errno == EINTR) continue;
            break;
        }
        // One bounded read from each ready stream prevents starvation.
        for (int i = 0; i < StreamCount; ++i) {
            if (!fds[i].revents) continue;
            if (fds[i].revents & POLLNVAL) {
                fds[i].fd = -1;
                continue;
            }
            ssize_t size = read(fds[i].fd, bytes, sizeof bytes);
            if (size > 0) {
                consume(console, (uint8_t)i, &lines[i], bytes, (size_t)size);
                memset_s(bytes, sizeof bytes, 0, (size_t)size);
            } else if (!size || (errno != EINTR && errno != EAGAIN)) {
                close(fds[i].fd);
                fds[i].fd = -1;
            }
        }
    }
    for (int i = 0; i < StreamCount; ++i)
        if (fds[i].fd >= 0) close(fds[i].fd);
    return NULL;
}

// Install both redirects as a pair. The launcher leaves /dev/null on these
// descriptors. Preserve it on any failure, including reader startup failure.
static bool redirectStreams(Console *console) {
    int saved[StreamCount] = {-1, -1}, savedFlags[StreamCount];
    int pipes[StreamCount][2] = {{-1, -1}, {-1, -1}};
    int changed = 0;
    bool ready = false;
    pthread_t thread;
    for (int i = 0; i < StreamCount; ++i) {
        int target = STDOUT_FILENO + i;
        savedFlags[i] = fcntl(target, F_GETFD);
        if (savedFlags[i] < 0 || (saved[i] = fcntl(target, F_DUPFD_CLOEXEC, 3)) < 0) goto done;
    }
    for (int i = 0; i < StreamCount; ++i) {
        if (pipe(pipes[i])) goto done;
        for (int k = 0; k < 2; ++k) {
            int fd = pipes[i][k];
            if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0) goto done;
        }
        console->readers[i] = pipes[i][0];
    }
    for (int i = 0; i < StreamCount; ++i) {
        int target = STDOUT_FILENO + i;
        if (dup2(pipes[i][1], target) < 0) goto done;
        changed++;
        if (fcntl(target, F_SETFD, FD_CLOEXEC) < 0 || fcntl(target, F_SETNOSIGPIPE, 1) < 0) goto done;
    }
    if (pthread_create(&thread, NULL, drain, console)) goto done;
    pthread_detach(thread);
    // The app has not entered main yet. Deliver newline-terminated prints
    // before the stdio buffer fills, without flushing arbitrary streams.
    setvbuf(stdout, NULL, _IOLBF, 0);
    ready = true;
done:
    for (int i = 0; i < StreamCount; ++i) {
        if (!ready && i < changed) {
            int target = STDOUT_FILENO + i;
            if (dup2(saved[i], target) >= 0) fcntl(target, F_SETFD, savedFlags[i]);
        }
        if (saved[i] >= 0) close(saved[i]);
        if (pipes[i][1] >= 0) close(pipes[i][1]);
        if (!ready && pipes[i][0] >= 0) close(pipes[i][0]);
    }
    return ready;
}

BOOL appsim_console_install(NSString *level) {
    if (![level isKindOfClass:NSString.class]) return NO;
    int minimum = 0;
    while (minimum < LevelCount && ![level isEqualToString:@(levels[minimum])]) minimum++;
    if (minimum == LevelCount) return NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Console *console = calloc(1, sizeof *console);
        if (!console) return;
        console->minimum = (uint8_t)minimum;
        console->start = nowMS();
        if (!redirectStreams(console)) {
            free(console);
            return;
        }
        os_unfair_lock_lock(&ringLock);
        installed = console;
        os_unfair_lock_unlock(&ringLock);
    });
    return installed && installed->minimum == minimum;
}

NSDictionary *appsim_console_read(uint64_t after, NSUInteger limit) {
    if (!limit || limit > PageSize) return @{@"error": @"invalid_request"};
    Entry page[PageSize];
    size_t count = 0;
    uint64_t next = after;
    os_unfair_lock_lock(&ringLock);
    Console *console = installed;
    if (!console) {
        os_unfair_lock_unlock(&ringLock);
        return @{@"error": @"unsupported"};
    }
    expire(console, nowMS() - console->start);
    uint64_t newest = console->newest;
    uint64_t oldest = console->count ? newest - console->count + 1 : 0;
    uint64_t overwritten = console->overwritten, expired = console->expired;
    if (oldest && after < newest) {
        uint64_t cursor = MAX(oldest, after + 1);
        count = (size_t)MIN(limit, newest - cursor + 1);
        for (size_t i = 0; i < count; ++i) page[i] = console->entries[(cursor + i - 1) % Capacity];
        next = cursor + count - 1;
    }
    os_unfair_lock_unlock(&ringLock);

    // Only fixed vocabulary and scalar values cross the process boundary.
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; ++i) {
        Entry e = page[i];
        [entries addObject:@{
            @"id": @(e.id), @"elapsed_ms": @(e.elapsed),
            @"source": e.stream == Output ? @"stdout" : @"stderr",
            @"level": @(levels[e.level]), @"inferred": e.inferred ? @YES : @NO,
            @"event": e.code == Redacted ? @"redacted" : @(codes[e.code]),
            @"truncated": e.truncated ? @YES : @NO,
        }];
    }
    return @{@"partial": @YES, @"level": @(levels[console->minimum]),
             @"oldest": @(oldest), @"next": @(next), @"more": count && next < newest ? @YES : @NO,
             @"overwritten": @(overwritten), @"expired": @(expired), @"entries": entries};
}
