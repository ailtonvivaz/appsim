// Exercise the native reader on real socket pairs with independent clocks.
// No platform sleep, live launch or changes to the shipping clock source.
#include <assert.h>
#include <stdint.h>
#include <time.h>

static uint64_t awake = 5000, continuous = 10000;

static uint64_t clock_sample(clockid_t clock) {
    assert(clock == CLOCK_MONOTONIC_RAW || clock == CLOCK_UPTIME_RAW);
    return (clock == CLOCK_UPTIME_RAW ? awake : continuous) * 1000000;
}

#define clock_gettime_nsec_np clock_sample
#include "../native/parent_guard.h"
#undef clock_gettime_nsec_np

static int accepts(AppsimPulse last, const void *records, size_t bytes, int closed) {
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    if (bytes) assert(write(pair[0], records, bytes) == (ssize_t)bytes);
    if (closed) assert(shutdown(pair[0], SHUT_WR) == 0);
    int result = appsim_parent_present(pair[1], &last, 0);
    assert(close(pair[0]) == 0 && close(pair[1]) == 0);
    return result;
}

int main(void) {
    assert(!appsim_launch_open(NULL) && !appsim_launch_open(""));
    assert(!appsim_launch_open("10000") && !appsim_launch_open("9999"));
    assert(appsim_launch_open("10001"));
    assert(!appsim_launch_open("-1") && !appsim_launch_open("10001x"));
    assert(!appsim_launch_open("18446744073709551616"));
    const AppsimPulse empty = {0}, release = {10000, 40000};
    assert(accepts(empty, &release, sizeof release, 0));
    assert(!accepts(empty, &release, sizeof release, 1));
    for (size_t n = 0; n < sizeof release; n++) {
        assert(!accepts(empty, &release, n, 1));
    }
    const AppsimPulse invalid[] = {
        {5000, 40000}, {10000, 10000}, {10001, 40000}, {10000, 40001},
        {UINT64_MAX, 0}, {1, UINT64_MAX}
    };
    for (size_t i = 0; i < sizeof invalid / sizeof invalid[0]; i++) {
        assert(!accepts(empty, &invalid[i], sizeof invalid[i], 0));
    }
    // The host was asleep. A valid owner can resume with the remaining awake
    // budget. Once its lease expires, an open socket cannot authorize startup.
    continuous = 39999;
    assert(accepts(release, NULL, 0, 0));
    continuous++;
    assert(!accepts(release, NULL, 0, 0));

    // A lease-only renewal can arrive between two original heartbeats.
    // It never changes the watchdog's deadline. Disallow owner jumps
    // that would require reviving a lapsed lease.
    continuous = 39999;
    const AppsimPulse renewed = {10000, 68000};
    assert(accepts(release, &renewed, sizeof renewed, 0));
    assert(!accepts(renewed, &renewed, sizeof renewed, 0));
    assert(!accepts(renewed, &release, sizeof release, 0));
    continuous = 45000;
    const AppsimPulse lapsed = {10000, 70000};
    assert(!accepts(release, &lapsed, sizeof lapsed, 0));
    assert(accepts(release, &renewed, sizeof renewed, 0));
    awake = 10000;
    assert(!accepts(release, &renewed, sizeof renewed, 0));

    // A suspended reader may drain consecutive pulses on resume. Neither a
    // stale original release nor a gap in supervision is repairable this way.
    awake = 12000;
    continuous = 47000;
    const AppsimPulse pending[] = {{13000, 50000}, {16000, 60000}};
    assert(accepts(release, pending, sizeof pending, 0));
    assert(!accepts(release, pending, sizeof pending, 1));
    assert(!accepts(release, &pending[1], sizeof pending[1], 0));
    assert(!accepts(release, NULL, 0, 0));
    assert(!accepts(empty, &release, sizeof release, 0));
    const AppsimPulse earlier = {15000, 49000};
    assert(!accepts(pending[0], &pending[0], sizeof pending[0], 0));
    assert(!accepts(pending[0], &earlier, sizeof earlier, 0));
    assert(!accepts(pending[1], &pending[0], sizeof pending[0], 0));
    return 0;
}
