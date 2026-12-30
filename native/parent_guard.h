#pragma once

#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

// One release byte, then pairs of absolute deadlines from App::pulse in
// src/parent.rs. The parent forwards the supervisor's original timestamp.
// Host sleep spends the owner lease but does not spend the heartbeat budget.
enum { AppsimSilenceMS = 5000, AppsimLeaseMS = 30000 };
typedef struct {
    uint64_t awake_until;
    uint64_t owner_until;
} AppsimPulse;
_Static_assert(sizeof(AppsimPulse) == 16, "unexpected pulse layout");

static inline uint64_t appsim_guard_now(clockid_t clock) {
    return clock_gettime_nsec_np(clock) / 1000000;
}

// The startup deadline is fixed at admission. Check it again when
// consuming a queued release and on both sides of image replacement.
// Later lease renewals must never revive an expired startup.
static inline int appsim_launch_open(const char *value) {
    if (!value || !*value) return 0;
    uint64_t deadline = 0;
    for (; *value; value++) {
        if (*value < '0' || *value > '9') return 0;
        unsigned digit = (unsigned)(*value - '0');
        if (deadline > (UINT64_MAX - digit) / 10) return 0;
        deadline = deadline * 10 + digit;
    }
    return appsim_guard_now(CLOCK_MONOTONIC_RAW) < deadline;
}

// Startup drains queued records and checks for EOF before proceeding. The
// watcher uses the same reader continuously, independently of app/UI traffic.
// An interrupted poll or a fragment of a record never resets the deadline.
static inline int appsim_parent_present(int fd, AppsimPulse *last, int watch) {
    if (fd < 0) return 0;
    AppsimPulse next;
    size_t used = 0;
    uint64_t limit = appsim_guard_now(CLOCK_UPTIME_RAW) + AppsimSilenceMS;
    if (last->awake_until > limit ||
        last->owner_until > appsim_guard_now(CLOCK_MONOTONIC_RAW) + AppsimLeaseMS) return 0;
    uint64_t due = last->awake_until ? last->awake_until : limit;
    for (;;) {
        uint64_t now = appsim_guard_now(CLOCK_UPTIME_RAW);
        int wait = (watch || !last->awake_until || used) && due > now ? (int)(due - now) : 0;
        struct pollfd channel = {.fd = fd, .events = POLLIN};
        int n = poll(&channel, 1, wait);
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) {
            if (used || !last->awake_until || appsim_guard_now(CLOCK_UPTIME_RAW) >= due) return 0;
            if (watch) continue;
            return appsim_guard_now(CLOCK_MONOTONIC_RAW) < last->owner_until;
        }
        if (n != 1 || channel.revents != POLLIN) return 0;
        ssize_t count = recv(fd, (char *)&next + used, sizeof next - used, MSG_DONTWAIT);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        used += (size_t)count;
        if (used != sizeof next) continue;
        now = appsim_guard_now(CLOCK_UPTIME_RAW);
        uint64_t continuous = appsim_guard_now(CLOCK_MONOTONIC_RAW);
        // A lease-only update keeps the exact heartbeat deadline. Both
        // clocks are monotone and at least one must advance. A jump of a
        // whole budget would mean the previous grant had already lapsed.
        if (next.awake_until < last->awake_until || next.awake_until > now + AppsimSilenceMS ||
            (next.awake_until == last->awake_until && next.owner_until == last->owner_until) ||
            (last->awake_until && next.awake_until - last->awake_until >= AppsimSilenceMS) ||
            next.owner_until < last->owner_until || next.owner_until > continuous + AppsimLeaseMS ||
            (last->owner_until && next.owner_until - last->owner_until >= AppsimLeaseMS) ||
            (!last->awake_until && (next.awake_until <= now || next.owner_until <= continuous)))
            return 0;
        *last = next;
        due = last->awake_until;
        used = 0;
    }
}

#if defined(APPSIM_TEST_HOOKS)
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>

// Controlled boundaries for the disposable fixture only. The launch sandbox
// already allows its own state directory. No extra endpoint or permission.
static inline void appsim_handoff_pause(const char *point) {
    const char *base = getenv("APPSIM_DIR");
    char wait[PATH_MAX], hit[PATH_MAX];
    if (!base || snprintf(wait, sizeof wait, "%s/state/wait-%s", base, point) >= (int)sizeof wait ||
        snprintf(hit, sizeof hit, "%s/state/hit-%s", base, point) >= (int)sizeof hit) _exit(75);
    if (access(wait, F_OK)) {
        if (errno != ENOENT) _exit(75);
        return;
    }
    int marker = open(hit, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (marker < 0 || close(marker)) _exit(75);
    for (unsigned i = 0; i < 800; ++i) {
        if (access(wait, F_OK)) {
            if (errno == ENOENT) return;
            break;
        }
        usleep(10000);
    }
    _exit(75);
}
#else
#define appsim_handoff_pause(point) ((void)0)
#endif
