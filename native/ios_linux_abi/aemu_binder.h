#ifndef AEMU_BINDER_H
#define AEMU_BINDER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* One SOCK_SEQPACKET endpoint per guest thread, matching the upstream
 * binderd wire protocol. The daemon side is the other endpoint. */
typedef struct {
    int guest_fd;
    int daemon_fd;
} AemuBinderPair;

int aemu_binder_pair(AemuBinderPair *pair);
int aemu_binder_send(int fd, const void *frame, size_t length);
int aemu_binder_receive(int fd, void *frame, size_t capacity);
void aemu_binder_close(AemuBinderPair *pair);

#ifdef __cplusplus
}
#endif

#endif
