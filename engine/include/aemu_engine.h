/*
 * AEmulator Plus for iOS — engine interface.
 *
 * The Android app runs a patched QEMU 8.2.4 linux-user build: guest Android programs call Linux
 * system calls on the host kernel, and the patch set adds the guest binder driver, the framebuffer,
 * TLS and identity bridges. iOS has no fork/exec, no /proc, no /dev/binder and no writable syscall
 * surface, so a linux-user engine cannot be ported; this engine is the closest working equivalent:
 * a full-system ARMv7-A machine (interpreter core, MMU, GIC, generic timer, PL011, virtio-mmio)
 * that boots the firmware's own kernel, plus the same guest-facing contracts the patch set provides
 * (a userspace binder implementation, a framebuffer device, audio and a user-mode network).
 *
 * GPL-3.0; see LICENSE and NOTICE.md.
 */
#ifndef AEMU_ENGINE_H
#define AEMU_ENGINE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AemuVm AemuVm;

typedef struct {
    const char *system_path;   /* system.img (ext4) */
    const char *data_path;     /* data.img (ext4) */
    const char *cache_path;    /* cache.img (ext4) */
    const char *kernel_path;   /* raw kernel extracted from boot.img */
    const char *ramdisk_path;  /* ramdisk extracted from boot.img */
    const char *dtb_path;      /* optional device tree */
    int width;                 /* guest screen width in pixels */
    int height;
    int dpi;
    int ram_mb;                /* 0 = automatic */
    int api_level;
    int gpu;                   /* 1 = hardware graphics bridge requested */
    int jit;                   /* 1 = try the JIT (needs a JIT entitlement) */
    int cores;
    int fb_hz;
    const char *cmdline;
} AemuConfig;

typedef struct {
    int running;
    int booted;
    int paused;
    int failed;
    uint64_t instructions;
    uint64_t uptime_ms;
    double fps;
    char status[160];
} AemuStats;

typedef struct {
    uint32_t pc;
    uint32_t cpsr;
    uint32_t r[16];
} AemuCpuState;

/* Lifecycle */
AemuVm *aemu_vm_create(const AemuConfig *cfg, char *err, size_t errlen);
void aemu_vm_destroy(AemuVm *vm);
int aemu_vm_start(AemuVm *vm);
void aemu_vm_stop(AemuVm *vm);
void aemu_vm_pause(AemuVm *vm, int paused);
int aemu_vm_stats(AemuVm *vm, AemuStats *out);

/* Display: XRGB8888 pixels, refreshed by the emulation thread. */
const uint32_t *aemu_vm_framebuffer(AemuVm *vm, int *width, int *height, uint64_t *generation);

/* Input */
void aemu_vm_touch(AemuVm *vm, int action, int x, int y, int pointer_id);
void aemu_vm_key(AemuVm *vm, int keycode, int down);
void aemu_vm_volume(AemuVm *vm, int up);
void aemu_vm_power(AemuVm *vm, int long_press);
void aemu_vm_rotate(AemuVm *vm, int degrees);

/* Log (host UART + guest console), NUL terminated. */
int aemu_vm_log(AemuVm *vm, char *buffer, size_t length);
void aemu_vm_clear_log(AemuVm *vm);

/* Audio: S16 stereo, pulled by the host audio unit. */
int aemu_vm_audio_rate(AemuVm *vm);
int aemu_vm_audio_read(AemuVm *vm, int16_t *frames, int frame_count);

/* Binder bridge: the same BC_/BR_ command semantics as the guest binder driver, in userspace. */
typedef struct {
    uint32_t handle;      /* 0 = context manager */
    uint32_t code;        /* transaction code */
    uint32_t data_size;
    uint8_t data[256];
} AemuBinderRequest;

typedef struct {
    int32_t status;       /* 0 = delivered, -1 = dead node */
    uint32_t code;
    uint32_t data_size;
    uint8_t data[512];
} AemuBinderReply;

int aemu_binder_transaction(AemuVm *vm, const AemuBinderRequest *request, AemuBinderReply *reply);
int aemu_binder_stats(AemuVm *vm, uint64_t *transactions, uint64_t *nodes);

/* Networking counters (virtio-net + user-mode NAT). */
void aemu_vm_network_stats(AemuVm *vm, uint64_t *rx_bytes, uint64_t *tx_bytes, uint32_t *ipv4);

/* Host CPU helpers */
void aemu_cpu_snapshot(AemuVm *vm, AemuCpuState *out);

/* brotli helper used by the importer for system.new.dat.br */
int aemu_brotli_decompress_file(const char *input, const char *output);

/* Interpreter core, exposed for the engine's own tests. */
typedef struct AemuMachine AemuMachine;
AemuMachine *aemu_machine_create(uint32_t ram_bytes);
void aemu_machine_destroy(AemuMachine *machine);
int aemu_machine_load(AemuMachine *machine, const void *data, size_t length, uint32_t address);
int aemu_machine_set_pc(AemuMachine *machine, uint32_t pc);
int aemu_machine_set_cpsr(AemuMachine *machine, uint32_t cpsr);
uint32_t aemu_machine_get_reg(AemuMachine *machine, int index);
uint64_t aemu_machine_step(AemuMachine *machine, uint64_t instructions);
int aemu_machine_faulted(AemuMachine *machine);
uint32_t aemu_machine_phys_read32(AemuMachine *machine, uint32_t address);
int aemu_machine_write32(AemuMachine *machine, uint32_t address, uint32_t value);

#ifdef __cplusplus
}
#endif

#endif /* AEMU_ENGINE_H */
