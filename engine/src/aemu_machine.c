/* The machine: RAM, PL011 console, GIC, generic timer, linear framebuffer, input, audio,
 * virtio-net and the binder bridge, plus the VM lifecycle used by the Swift app. */
#include "aemu_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>

uint64_t aemu_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

void aemu_log_write(AemuMachine *m, const char *text) {
    size_t length = strlen(text);
    if (length == 0) return;
    pthread_mutex_lock(&m->lock);
    if (length >= AEMU_LOG_SIZE) {
        memcpy(m->log, text + length - (AEMU_LOG_SIZE - 1), AEMU_LOG_SIZE - 1);
        m->log_len = AEMU_LOG_SIZE - 1;
    } else {
        if (m->log_len + length >= AEMU_LOG_SIZE) {
            size_t drop = m->log_len + length - (AEMU_LOG_SIZE - 1);
            memmove(m->log, m->log + drop, m->log_len - drop);
            m->log_len -= drop;
        }
        memcpy(m->log + m->log_len, text, length);
        m->log_len += length;
    }
    m->log[m->log_len] = 0;
    pthread_mutex_unlock(&m->lock);
}

void aemu_log_printf(AemuMachine *m, const char *fmt, ...) {
    char buffer[1024];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buffer, sizeof(buffer), fmt, args);
    va_end(args);
    aemu_log_write(m, buffer);
}

void aemu_uart_putc(AemuMachine *m, char c) {
    char text[2] = { c, 0 };
    aemu_log_write(m, text);
}

void aemu_fb_init(AemuMachine *m, int width, int height) {
    if (width <= 0) width = 540;
    if (height <= 0) height = 960;
    m->fb_width = width;
    m->fb_height = height;
    m->fb = (uint32_t *)calloc((size_t)width * height, sizeof(uint32_t));
    m->fb_generation = 1;
}

void aemu_fb_touch(AemuMachine *m) {
    m->fb_generation++;
    m->fb_dirty = 1;
}

void aemu_input_push_touch(AemuMachine *m, int action, int x, int y, int pointer) {
    int next = (m->input.rx_tail[0] + 1) & 4095;
    if (next == m->input.rx_head[0]) return;
    m->input.rx[0][m->input.rx_tail[0]] = 0x80000000u | ((uint32_t)(action & 0xFF) << 24) |
                                          ((uint32_t)(pointer & 0xFF) << 16) |
                                          ((uint32_t)(x & 0x7FFF) << 8) | 0;
    m->input.rx_tail[0] = next;
    m->input.rx[0][m->input.rx_tail[0]] = ((uint32_t)(y & 0xFFFF) << 16) | (uint32_t)(x & 0xFFFF);
    m->input.rx_tail[0] = (m->input.rx_tail[0] + 1) & 4095;
    m->input.touch_x = x;
    m->input.touch_y = y;
    m->input.touch_down = action != 1;
}

void aemu_input_push_key(AemuMachine *m, uint32_t key, int down) {
    int next = (m->input.key_tail + 1) & 255;
    if (next == m->input.key_head) return;
    m->input.keys[m->input.key_tail] = key | (down ? 0x80000000u : 0);
    m->input.key_tail = next;
}

void aemu_audio_write(AemuMachine *m, int16_t sample) {
    int next = (m->audio.tail + 1) & 16383;
    if (next == m->audio.head) return;
    m->audio.ring[m->audio.tail] = sample;
    m->audio.tail = next;
}

int aemu_audio_read(AemuMachine *m, int16_t *out, int frames) {
    int produced = 0;
    while (produced < frames) {
        if (m->audio.head == m->audio.tail) {
            for (int c = 0; c < 2; c++) out[produced * 2 + c] = 0;
        } else {
            out[produced * 2] = m->audio.ring[m->audio.head & 16383];
            m->audio.head++;
            out[produced * 2 + 1] = out[produced * 2];
        }
        produced++;
    }
    return produced;
}

AemuMachine *aemu_machine_create(uint32_t ram_bytes) {
    AemuMachine *m = (AemuMachine *)calloc(1, sizeof(AemuMachine));
    if (!m) return NULL;
    if (ram_bytes < (64u << 20)) ram_bytes = 64u << 20;
    m->ram_size = ram_bytes;
    m->ram = (uint8_t *)calloc(1, ram_bytes);
    if (!m->ram) { free(m); return NULL; }
    pthread_mutex_init(&m->lock, NULL);
    m->audio.rate = 48000;
    m->guest_ip = 0x0A00020Fu;
    aemu_cpu_reset(m, AEMU_RAM_BASE + 0x8000);
    aemu_net_reset(m);
    m->start_ms = aemu_now_ms();
    return m;
}

void aemu_machine_destroy(AemuMachine *m) {
    if (!m) return;
    if (m->binder) aemu_binder_destroy(m->binder);
    free(m->ram);
    free(m->fb);
    pthread_mutex_destroy(&m->lock);
    free(m);
}

int aemu_machine_load(AemuMachine *m, const void *data, size_t length, uint32_t address) {
    if (!m || !data) return -1;
    if (address < AEMU_RAM_BASE) return -1;
    uint32_t offset = address - AEMU_RAM_BASE;
    if (offset + length > m->ram_size) return -1;
    memcpy(m->ram + offset, data, length);
    return 0;
}

int aemu_machine_set_pc(AemuMachine *m, uint32_t pc) {
    if (!m) return -1;
    m->cpu.r[15] = pc;
    return 0;
}

int aemu_machine_set_cpsr(AemuMachine *m, uint32_t cpsr) {
    if (!m) return -1;
    m->cpu.cpsr = cpsr;
    return 0;
}

uint32_t aemu_machine_get_reg(AemuMachine *m, int index) {
    if (!m || index < 0 || index > 15) return 0;
    return m->cpu.r[index];
}

int aemu_machine_faulted(AemuMachine *m) { return m ? m->faulted : 1; }

uint32_t aemu_machine_phys_read32(AemuMachine *m, uint32_t address) {
    return aemu_bus_read(m, address, 4, NULL);
}

int aemu_machine_write32(AemuMachine *m, uint32_t address, uint32_t value) {
    int fault = 0;
    aemu_bus_write(m, address, 4, value, &fault);
    return fault ? -1 : 0;
}

uint64_t aemu_machine_step(AemuMachine *m, uint64_t instructions) {
    return aemu_cpu_run(m, instructions);
}

/* ---- 64-bit machine (AArch64) ---- */

AemuMachine *aemu_machine_create64(uint64_t ram_bytes) {
    AemuMachine *m = (AemuMachine *)calloc(1, sizeof(AemuMachine));
    if (!m) return NULL;
    if (ram_bytes < (256ull << 20)) ram_bytes = 256ull << 20;
    if (ram_bytes > 0x80000000ull) ram_bytes = 0x80000000ull;
    m->is64 = 1;
    m->ram_size = (uint32_t)ram_bytes;
    m->ram = (uint8_t *)calloc(1, (size_t)ram_bytes);
    if (!m->ram) { free(m); return NULL; }
    pthread_mutex_init(&m->lock, NULL);
    m->audio.rate = 48000;
    m->guest_ip = 0x0A00020Fu;
    aemu_cpu64_reset(m, AEMU_RAM_BASE + 0x80000);
    aemu_net_reset(m);
    m->start_ms = aemu_now_ms();
    return m;
}

int aemu_machine_load64(AemuMachine *m, const void *data, size_t length, uint64_t address) {
    if (!m || !data) return -1;
    if (address < AEMU_RAM_BASE) return -1;
    uint64_t offset = address - AEMU_RAM_BASE;
    if (offset + length > m->ram_size) return -1;
    memcpy(m->ram + offset, data, length);
    return 0;
}

int aemu_machine_set_pc64(AemuMachine *m, uint64_t pc) {
    if (!m) return -1;
    m->cpu64.pc = pc;
    return 0;
}

uint64_t aemu_machine_step64(AemuMachine *m, uint64_t instructions) {
    if (!m) return 0;
    return aemu_cpu64_run(m, instructions);
}

uint64_t aemu_machine_get_x(AemuMachine *m, int index) {
    if (!m || index < 0 || index > 30) return 0;
    return m->cpu64.x[index];
}

int aemu_machine_set_x(AemuMachine *m, int index, uint64_t value) {
    if (!m || index < 0 || index > 30) return -1;
    m->cpu64.x[index] = value;
    return 0;
}

int aemu_machine_faulted64(AemuMachine *m) { return m ? m->faulted : 1; }

