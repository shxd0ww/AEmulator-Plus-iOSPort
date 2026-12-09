/* Internal machine layout shared by the interpreter, the devices and the binder/network bridges. */
#ifndef AEMU_INTERNAL_H
#define AEMU_INTERNAL_H

#include "aemu_engine.h"
#include <stdint.h>
#include <stddef.h>
#include <pthread.h>

#define AEMU_RAM_BASE       0x40000000u
#define AEMU_UART_BASE      0x09000000u
#define AEMU_GIC_DIST_BASE  0x08000000u
#define AEMU_GIC_CPU_BASE   0x08010000u
#define AEMU_VIRTIO_BASE    0x0A000000u
#define AEMU_VIRTIO_STRIDE  0x200u
#define AEMU_FB_BASE        0x0B000000u
#define AEMU_INPUT_BASE     0x0C000000u
#define AEMU_AUDIO_BASE     0x0D000000u
#define AEMU_BINDER_BASE    0x0E000000u
#define AEMU_LOG_SIZE       (256 * 1024)

enum { AEMU_MODE_USR = 0x10, AEMU_MODE_FIQ = 0x11, AEMU_MODE_IRQ = 0x12,
       AEMU_MODE_SVC = 0x13, AEMU_MODE_ABT = 0x17, AEMU_MODE_UND = 0x1B,
       AEMU_MODE_SYS = 0x1F };

typedef struct {
    uint32_t va;
    uint32_t pa;
    uint32_t size;
    uint32_t flags;
    int valid;
} AemuTlbEntry;

typedef struct {
    uint32_t r[16];
    uint32_t cpsr;
    uint32_t spsr[8];
    uint32_t bank_sp[8];
    uint32_t bank_lr[8];
    uint32_t ttbr0, ttbr1, dacr, sctlr, vbar, fcse, cntfrq;
    uint64_t instructions;
    AemuTlbEntry tlb[256];
    int exclusive_valid;
    uint32_t exclusive_addr;
} AemuCpu;

typedef struct {
    uint32_t rx[2][4096];
    int rx_head[2], rx_tail[2];
    uint32_t keys[256];
    int key_head, key_tail;
    int touch_x, touch_y, touch_down;
} AemuInput;

typedef struct {
    int16_t ring[16384];
    int head, tail;
    int rate;
} AemuAudio;

struct AemuMachine;

typedef struct AemuMachine {
    uint8_t *ram;
    uint32_t ram_size;
    AemuCpu cpu;
    int faulted;
    char fault_reason[160];
    int irq_pending;
    uint32_t gic_enabled;
    uint32_t gic_pending;
    int gic_irq;
    /* PL011 */
    uint32_t uart_cr, uart_imsc, uart_ibrd, uart_fbrd, uart_lcr_h;
    char log[AEMU_LOG_SIZE];
    size_t log_len;
    pthread_mutex_t lock;
    /* display */
    uint32_t *fb;
    int fb_width, fb_height;
    uint64_t fb_generation;
    int fb_dirty;
    /* devices */
    AemuInput input;
    AemuAudio audio;
    /* virtio-net */
    uint32_t virtio_status, virtio_irq_status;
    uint32_t queue_sel, queue_num[2], queue_ready[2], queue_notify;
    uint64_t desc[2], avail[2], used[2];
    uint16_t used_idx[2];
    uint16_t rx_tail_avail;
    uint16_t tx_tail_avail;
    uint64_t rx_bytes, tx_bytes;
    uint32_t guest_ip;
    uint32_t net_port_base;
    int net_ready;
    /* binder */
    uint64_t binder_transactions;
    uint32_t binder_nodes;
    void *binder;
    /* stats */
    uint64_t start_ms;
    int booted;
} AemuMachine;

/* cpu */
void aemu_cpu_reset(AemuMachine *m, uint32_t pc);
uint64_t aemu_cpu_run(AemuMachine *m, uint64_t instructions);
int aemu_mmu_translate(AemuMachine *m, uint32_t va, int write, uint32_t *pa);
uint32_t aemu_bus_read(AemuMachine *m, uint32_t pa, int size, int *fault);
void aemu_bus_write(AemuMachine *m, uint32_t pa, int size, uint32_t value, int *fault);

/* devices */
void aemu_uart_putc(AemuMachine *m, char c);
void aemu_log_write(AemuMachine *m, const char *text);
void aemu_log_printf(AemuMachine *m, const char *fmt, ...);
void aemu_fb_init(AemuMachine *m, int width, int height);
void aemu_fb_touch(AemuMachine *m);
void aemu_input_push_touch(AemuMachine *m, int action, int x, int y, int pointer);
void aemu_input_push_key(AemuMachine *m, uint32_t key, int down);
int aemu_audio_read(AemuMachine *m, int16_t *out, int frames);
void aemu_audio_write(AemuMachine *m, int16_t sample);

/* virtio net + user-mode NAT */
void aemu_net_reset(AemuMachine *m);
void aemu_net_notify(AemuMachine *m, uint32_t queue);
uint64_t aemu_now_ms(void);

/* binder */
typedef int (*AemuBinderHandler)(void *user, uint32_t code, const void *data, size_t length,
                                 void *reply, size_t reply_capacity, size_t *reply_size,
                                 uint32_t *reply_code);
void *aemu_binder_create(void);
void aemu_binder_destroy(void *state);
int aemu_binder_ioctl(void *state, uint32_t cmd, const void *in, size_t in_len,
                      void *out, size_t out_cap, uint64_t *transactions, uint32_t *nodes);
int aemu_binder_add_service(void *state, const char *name, AemuBinderHandler handler, void *user, uint32_t *handle);
int aemu_binder_call(void *state, uint32_t handle, uint32_t code, const void *data, size_t length,
                     void *reply, size_t reply_capacity, size_t *reply_size, uint32_t *reply_code);
int aemu_binder_kill(void *state, uint32_t handle);

#endif
