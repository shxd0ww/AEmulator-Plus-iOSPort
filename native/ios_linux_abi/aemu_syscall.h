#ifndef AEMU_SYSCALL_H
#define AEMU_SYSCALL_H

#include "aemu_ios.h"

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AemuSyscall AemuSyscall;

typedef struct {
    void *opaque;
    int (*read_memory)(void *opaque, uint32_t address, void *buffer, size_t length);
    int (*write_memory)(void *opaque, uint32_t address, const void *buffer, size_t length);
} AemuMemoryOps;

AemuSyscall *aemu_syscall_create(const char *sandbox_root, const aemu_callbacks *callbacks,
                                 const AemuMemoryOps *memory, const aemu_framebuffer *framebuffer);
void aemu_syscall_destroy(AemuSyscall *syscall);

/* Copies the guest /dev/fb0 region into the caller's RGBA buffer and invokes
 * the present callback. Safe to call when no framebuffer is configured. */
void aemu_syscall_present(AemuSyscall *syscall);

/* Returns 1 when the guest exited; exit_code is then set. */
int aemu_syscall_dispatch(AemuSyscall *syscall, uint32_t number,
                          uint32_t a0, uint32_t a1, uint32_t a2,
                          uint32_t a3, uint32_t a4, uint32_t a5,
                          uint32_t *result, uint32_t *exit_code);

#ifdef __cplusplus
}
#endif

#endif
