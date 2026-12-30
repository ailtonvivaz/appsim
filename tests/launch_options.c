// Exercise the startup frame on a blocking local socket. A live writer
// never sends more bytes, so an incomplete frame must fail immediately.
#include <assert.h>
#include <unistd.h>

#include "../native/launch_options.h"

enum { HEADER = 6, LIMIT = 2048, GUARD = 0xa5 };
_Static_assert(APPSIM_MAX_INITIAL_URL == LIMIT, "unexpected launch URL limit");

static void check(const uint8_t *frame, size_t count, int eof, int expected) {
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    if (count >= HEADER) {
        // The supervisor writes the versioned prefix, size and payload separately.
        assert(write(pair[0], frame, 4) == 4);
        assert(write(pair[0], frame + 4, 2) == 2);
        if (count > HEADER) {
            size_t length = count - HEADER;
            assert(write(pair[0], frame + HEADER, length) == (ssize_t)length);
        }
    } else if (count) {
        assert(write(pair[0], frame, count) == (ssize_t)count);
    }
    if (eof) assert(shutdown(pair[0], SHUT_WR) == 0);

    uint8_t output[LIMIT + 2];
    memset(output, GUARD, sizeof output);
    int result = appsim_read_launch_options(pair[1], output + 1);
    assert(output[0] == GUARD && output[LIMIT + 1] == GUARD);
    assert(result == expected);
    if (result >= 0) {
        assert(count == HEADER + (size_t)result);
        assert(memcmp(output + 1, frame + HEADER, (size_t)result) == 0);
    }
    assert(close(pair[0]) == 0);
    assert(close(pair[1]) == 0);
}

int main(void) {
    alarm(5);
    uint8_t frame[HEADER + LIMIT + 1] = {'A', 'S', 'L', 1, 0, 0};
    for (size_t i = 0; i <= LIMIT; i++) frame[HEADER + i] = (uint8_t)('a' + i % 26);
    for (int length = 0; length <= LIMIT; length++) {
        frame[4] = (uint8_t)(length >> 8);
        frame[5] = (uint8_t)length;
        check(frame, HEADER + length, 0, length);
    }

    // The largest frame must reject every truncation, including the empty
    // socket, both with a silent writer and with an explicit end of input.
    for (size_t count = 0; count < HEADER + LIMIT; count++) {
        check(frame, count, 0, -1);
        check(frame, count, 1, -1);
    }
    check(frame, HEADER + LIMIT, 1, -1); // EOF instead of a live control channel.
    check(frame, sizeof frame, 0, -1);   // An unexpected trailing byte.
    frame[5] = 1;
    check(frame, sizeof frame, 0, -1);   // Complete 2049-byte payload.
    frame[4] = frame[5] = 0xff;
    check(frame, HEADER, 0, -1);

    frame[4] = frame[5] = 0;
    check(frame, HEADER, 1, -1);
    check(frame, HEADER + 1, 0, -1);
    for (size_t i = 0; i < 4; i++) {
        frame[i] ^= 1;
        check(frame, HEADER, 0, -1);
        frame[i] ^= 1;
    }
    frame[3] = 2;
    check(frame, HEADER, 0, -1);
    frame[3] = 1;

    static const uint8_t url[] = "counter://open/a%2Fb?label=caf\xc3\xa9#end";
    frame[5] = sizeof url - 1;
    memcpy(frame + HEADER, url, sizeof url - 1);
    check(frame, HEADER + frame[5], 0, frame[5]);
    for (size_t i = 0; i < sizeof url - 1; i++) {
        frame[HEADER + i] = 0;
        check(frame, HEADER + frame[5], 0, -1);
        frame[HEADER + i] = url[i];
    }
    alarm(0);
    return 0;
}
