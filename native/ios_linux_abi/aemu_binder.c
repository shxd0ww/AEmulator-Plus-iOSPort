#include "aemu_binder.h"

#include <errno.h>
#include <sys/socket.h>
#include <unistd.h>

int aemu_binder_pair(AemuBinderPair *pair) {
    if (!pair) return -EINVAL;
    int fds[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_SEQPACKET, 0, fds) != 0) {
        /* Darwin does not implement SOCK_SEQPACKET for every AF_UNIX pair;
         * SOCK_DGRAM keeps the message boundaries the binder protocol needs. */
        if (socketpair(AF_UNIX, SOCK_DGRAM, 0, fds) != 0) return -errno;
    }
    pair->guest_fd = fds[0];
    pair->daemon_fd = fds[1];
    return 0;
}

int aemu_binder_send(int fd, const void *frame, size_t length) {
    ssize_t sent;
    do {
        sent = send(fd, frame, length, 0);
    } while (sent < 0 && errno == EINTR);
    return sent < 0 ? -errno : (int)sent;
}

int aemu_binder_receive(int fd, void *frame, size_t capacity) {
    ssize_t got;
    do {
        got = recv(fd, frame, capacity, 0);
    } while (got < 0 && errno == EINTR);
    return got < 0 ? -errno : (int)got;
}

void aemu_binder_close(AemuBinderPair *pair) {
    if (!pair) return;
    if (pair->guest_fd >= 0) close(pair->guest_fd);
    if (pair->daemon_fd >= 0) close(pair->daemon_fd);
    pair->guest_fd = -1;
    pair->daemon_fd = -1;
}
