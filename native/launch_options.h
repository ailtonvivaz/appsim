#pragma once

#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>

enum { APPSIM_MAX_INITIAL_URL = 2048 };

// The supervisor queues all bytes before the parent can release the launcher.
// A partial prefix is a launch failure. Never wait for another writer or
// consume a future request as a continuation of a damaged startup record.
static inline int appsim_initial_read(int fd, uint8_t *bytes, size_t size) {
    while (size) {
        ssize_t n = recv(fd, bytes, size, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        bytes += n;
        size -= (size_t)n;
    }
    return 0;
}

static inline int appsim_read_launch_options(int fd, uint8_t bytes[APPSIM_MAX_INITIAL_URL]) {
    uint8_t header[6];
    if (appsim_initial_read(fd, header, sizeof(header)) || memcmp(header, "ASL\x01", 4)) return -1;
    size_t length = ((size_t)header[4] << 8) | header[5];
    if (length > APPSIM_MAX_INITIAL_URL || appsim_initial_read(fd, bytes, length)
        || memchr(bytes, 0, length)) return -1;
    // The agent has not greeted the supervisor yet. There can be no request.
    uint8_t extra;
    ssize_t n;
    do { n = recv(fd, &extra, 1, MSG_DONTWAIT | MSG_PEEK); } while (n < 0 && errno == EINTR);
    return n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) ? (int)length : -1;
}
