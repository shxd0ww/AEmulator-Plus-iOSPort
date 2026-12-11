#ifndef AEMU_IOS_H
#define AEMU_IOS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    AEMU_OK = 0,
    AEMU_ERR_ARGUMENT = -1,
    AEMU_ERR_ELF = -2,
    AEMU_ERR_MEMORY = -3,
    AEMU_ERR_CPU = -4,
    AEMU_ERR_STOPPED = -5
} aemu_status;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t stride;          /* bytes per row; 0: width * 4 */
    uint8_t *pixels;          /* RGBA8888, owned by the caller */
    void (*present)(void *user, const uint8_t *rgba, uint32_t width,
                    uint32_t height, uint32_t stride);
    void *user;
} aemu_framebuffer;

typedef struct {
    const uint8_t *elf;
    size_t elf_size;
    int use_jit;              /* 1: Unicorn TCG, 0: built-in interpreter */
    uint32_t guest_base;      /* 0: use the ELF link address */
    size_t stack_size;        /* 0: default 64 KiB */
    const char *sandbox_root; /* host directory backing /system, /data, ... */
    aemu_framebuffer *framebuffer; /* optional /dev/fb0 backing store */
} aemu_config;

typedef struct {
    void *user;
    void (*on_output)(void *user, const char *bytes, size_t length);
    void (*on_log)(void *user, const char *message);
    void (*on_status)(void *user, const char *message);
} aemu_callbacks;

/* Runs one guest ELF in-process. Returns the guest exit code (0..255) or a
 * negative aemu_status. The call is restartable; no engine state survives it. */
int aemu_run(const aemu_config *config, const aemu_callbacks *callbacks);

/* Stops the currently running engine, if any. Safe to call from another thread. */
void aemu_stop(void);

/* Last error message for the current thread. */
const char *aemu_last_error(void);

#ifdef __cplusplus
}
#endif

#endif
