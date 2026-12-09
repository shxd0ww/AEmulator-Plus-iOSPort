/* The machine: RAM, PL011 console, GIC, generic timer, linear framebuffer, input, audio,
 * virtio-net and the binder bridge, plus the VM lifecycle used by the Swift app. */
#include "aemu_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <time.h>
#include <unistd.h>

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

/* ---- ATAGS (the boot protocol of the 2.6-3.x Android kernels) ---- */

static uint32_t atag_write(uint8_t *ram, uint32_t offset, uint32_t tag, const uint32_t *values, uint32_t count) {
    uint32_t *p = (uint32_t *)(ram + offset);
    p[0] = 2 + count;
    p[1] = tag;
    for (uint32_t i = 0; i < count; i++) p[2 + i] = values[i];
    return offset + (2 + count) * 4;
}

static uint32_t build_atags(AemuMachine *m, uint32_t atags_addr, uint32_t initrd_addr,
                            uint32_t initrd_size, const char *cmdline) {
    uint8_t *ram = m->ram;
    uint32_t offset = atags_addr - AEMU_RAM_BASE;
    uint32_t values[4];
    values[0] = 0; values[1] = 0; values[2] = 0;
    offset = atag_write(ram, offset, 0x54410001, values, 3); /* ATAG_CORE */
    values[0] = m->ram_size;
    values[1] = AEMU_RAM_BASE;
    offset = atag_write(ram, offset, 0x54410002, values, 2); /* ATAG_MEM */
    if (initrd_addr && initrd_size) {
        values[0] = initrd_addr;
        values[1] = initrd_size;
        offset = atag_write(ram, offset, 0x54410003, values, 2); /* ATAG_INITRD2 */
    }
    if (cmdline && *cmdline) {
        uint32_t length = (uint32_t)strlen(cmdline) + 1;
        uint32_t words = (length + 3) / 4;
        uint32_t *p = (uint32_t *)(ram + offset);
        p[0] = 2 + words;
        p[1] = 0x54410009; /* ATAG_CMDLINE */
        memset(p + 2, 0, words * 4);
        memcpy(p + 2, cmdline, length);
        offset += (2 + words) * 4;
    }
    offset = atag_write(ram, offset, 0x00000000, values, 0); /* ATAG_NONE */
    return offset;
}

/* ---- the VM ---- */

struct AemuVm {
    AemuConfig config;
    AemuMachine *machine;
    pthread_t thread;
    pthread_mutex_t lock;
    int thread_started;
    volatile int stop;
    volatile int paused;
    int failed;
    char status[160];
    double fps;
    uint64_t last_frame_ms;
    uint64_t frames;
    int low_power;
};

static int read_file(const char *path, uint8_t **out, size_t *length) {
    if (!path || !*path) return -1;
    FILE *file = fopen(path, "rb");
    if (!file) return -1;
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    fseek(file, 0, SEEK_SET);
    if (size <= 0) { fclose(file); return -1; }
    uint8_t *data = (uint8_t *)malloc((size_t)size);
    if (!data) { fclose(file); return -1; }
    size_t got = fread(data, 1, (size_t)size, file);
    fclose(file);
    if (got != (size_t)size) { free(data); return -1; }
    *out = data;
    *length = (size_t)size;
    return 0;
}

static void *vm_thread(void *argument) {
    AemuVm *vm = (AemuVm *)argument;
    AemuMachine *m = vm->machine;
    uint64_t last_stats = aemu_now_ms();
    uint64_t frames_at_stats = m->fb_generation;
    while (!vm->stop) {
        if (vm->paused) {
            usleep(5000);
            continue;
        }
        aemu_cpu_run(m, 50000);
        if (m->faulted) {
            pthread_mutex_lock(&vm->lock);
            vm->failed = 1;
            snprintf(vm->status, sizeof(vm->status), "%s", m->fault_reason);
            pthread_mutex_unlock(&vm->lock);
            aemu_log_printf(m, "\n[aemu] guest stopped: %s\n", m->fault_reason);
            break;
        }
        uint64_t now = aemu_now_ms();
        if (now - last_stats >= 1000) {
            double elapsed = (double)(now - last_stats) / 1000.0;
            pthread_mutex_lock(&vm->lock);
            vm->fps = (double)(m->fb_generation - frames_at_stats) / elapsed;
            frames_at_stats = m->fb_generation;
            pthread_mutex_unlock(&vm->lock);
            last_stats = now;
        }
        if (!m->booted && m->log_len > 0) {
            m->booted = 1;
            pthread_mutex_lock(&vm->lock);
            snprintf(vm->status, sizeof(vm->status), "kernel running");
            pthread_mutex_unlock(&vm->lock);
        }
        m->irq_pending = (m->gic_enabled != 0);
        usleep(vm->low_power ? 20000 : 4000);
    }
    pthread_mutex_lock(&vm->lock);
    if (!vm->failed) snprintf(vm->status, sizeof(vm->status), vm->stop ? "stopped" : "exited");
    pthread_mutex_unlock(&vm->lock);
    return NULL;
}

AemuVm *aemu_vm_create(const AemuConfig *cfg, char *err, size_t errlen) {
    if (!cfg) return NULL;
    AemuVm *vm = (AemuVm *)calloc(1, sizeof(AemuVm));
    if (!vm) return NULL;
    vm->config = *cfg;
    pthread_mutex_init(&vm->lock, NULL);
    uint32_t ram_mb = (uint32_t)(cfg->ram_mb > 0 ? cfg->ram_mb : 512);
    if (ram_mb < 128) ram_mb = 128;
    vm->machine = aemu_machine_create(ram_mb << 20);
    if (!vm->machine) { free(vm); return NULL; }
    aemu_fb_init(vm->machine, cfg->width, cfg->height);
    vm->machine->binder = aemu_binder_create();

    size_t kernel_length = 0;
    uint8_t *kernel = NULL;
    if (read_file(cfg->kernel_path, &kernel, &kernel_length) != 0) {
        if (err) snprintf(err, errlen, "kernel image not found");
        aemu_vm_destroy(vm);
        return NULL;
    }
    int is_arm64 = kernel_length > 0x3C && memcmp(kernel + 0x38, "ARM\x64", 4) == 0;
    if (is_arm64) {
        if (err) snprintf(err, errlen, "arm64 firmware needs the 64-bit engine");
        free(kernel);
        aemu_vm_destroy(vm);
        return NULL;
    }
    uint32_t entry = AEMU_RAM_BASE + 0x8000;
    aemu_machine_load(vm->machine, kernel, kernel_length, entry);
    aemu_log_printf(vm->machine, "[aemu] kernel %zu bytes loaded at 0x%08X\n", kernel_length, entry);
    free(kernel);

    uint32_t initrd_addr = 0, initrd_size = 0;
    size_t ramdisk_length = 0;
    uint8_t *ramdisk = NULL;
    if (read_file(cfg->ramdisk_path, &ramdisk, &ramdisk_length) == 0) {
        initrd_addr = AEMU_RAM_BASE + 0x01000000;
        initrd_size = (uint32_t)ramdisk_length;
        if (initrd_addr - AEMU_RAM_BASE + initrd_size < vm->machine->ram_size) {
            aemu_machine_load(vm->machine, ramdisk, ramdisk_length, initrd_addr);
            aemu_log_printf(vm->machine, "[aemu] ramdisk %zu bytes at 0x%08X\n", ramdisk_length, initrd_addr);
        } else {
            initrd_addr = 0;
        }
        free(ramdisk);
    }

    size_t dtb_length = 0;
    uint8_t *dtb = NULL;
    if (read_file(cfg->dtb_path, &dtb, &dtb_length) == 0) {
        aemu_machine_load(vm->machine, dtb, dtb_length, AEMU_RAM_BASE);
        free(dtb);
    } else {
        build_atags(vm->machine, AEMU_RAM_BASE + 0x100, initrd_addr, initrd_size, cfg->cmdline);
    }
    AemuCpu *cpu = &vm->machine->cpu;
    cpu->r[0] = 0;
    cpu->r[1] = 2007; /* ARM machine type: generic */
    cpu->r[2] = AEMU_RAM_BASE + 0x100;
    cpu->r[15] = entry;
    cpu->cpsr = AEMU_MODE_SVC | 0xC0;
    snprintf(vm->status, sizeof(vm->status), "kernel loaded");
    return vm;
}

void aemu_vm_destroy(AemuVm *vm) {
    if (!vm) return;
    aemu_vm_stop(vm);
    if (vm->thread_started) pthread_join(vm->thread, NULL);
    aemu_machine_destroy(vm->machine);
    pthread_mutex_destroy(&vm->lock);
    free(vm);
}

int aemu_vm_start(AemuVm *vm) {
    if (!vm || vm->thread_started) return -1;
    vm->stop = 0;
    if (pthread_create(&vm->thread, NULL, vm_thread, vm) != 0) return -1;
    vm->thread_started = 1;
    pthread_mutex_lock(&vm->lock);
    snprintf(vm->status, sizeof(vm->status), "running");
    pthread_mutex_unlock(&vm->lock);
    return 0;
}

void aemu_vm_stop(AemuVm *vm) {
    if (!vm) return;
    vm->stop = 1;
}

void aemu_vm_pause(AemuVm *vm, int paused) {
    if (!vm) return;
    vm->paused = paused;
}

int aemu_vm_stats(AemuVm *vm, AemuStats *out) {
    if (!vm || !out) return -1;
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&vm->lock);
    out->running = vm->thread_started && !vm->stop;
    out->booted = vm->machine->booted;
    out->paused = vm->paused;
    out->failed = vm->failed;
    out->instructions = vm->machine->cpu.instructions;
    out->uptime_ms = aemu_now_ms() - vm->machine->start_ms;
    out->fps = vm->fps;
    snprintf(out->status, sizeof(out->status), "%s", vm->status);
    pthread_mutex_unlock(&vm->lock);
    return 0;
}

const uint32_t *aemu_vm_framebuffer(AemuVm *vm, int *width, int *height, uint64_t *generation) {
    if (!vm) return NULL;
    if (width) *width = vm->machine->fb_width;
    if (height) *height = vm->machine->fb_height;
    if (generation) *generation = vm->machine->fb_generation;
    return vm->machine->fb;
}

void aemu_vm_touch(AemuVm *vm, int action, int x, int y, int pointer_id) {
    if (!vm) return;
    aemu_input_push_touch(vm->machine, action, x, y, pointer_id);
}

void aemu_vm_key(AemuVm *vm, int keycode, int down) {
    if (!vm) return;
    aemu_input_push_key(vm->machine, (uint32_t)keycode, down);
}

void aemu_vm_volume(AemuVm *vm, int up) {
    if (!vm) return;
    aemu_input_push_key(vm->machine, up ? 115 : 114, 1);
    aemu_input_push_key(vm->machine, up ? 115 : 114, 0);
}

void aemu_vm_power(AemuVm *vm, int long_press) {
    if (!vm) return;
    aemu_input_push_key(vm->machine, 116, 1);
    if (!long_press) aemu_input_push_key(vm->machine, 116, 0);
    else {
        usleep(700000);
        aemu_input_push_key(vm->machine, 116, 0);
    }
}

void aemu_vm_rotate(AemuVm *vm, int degrees) {
    if (!vm) return;
    int width = vm->machine->fb_width;
    int height = vm->machine->fb_height;
    int quarter = ((degrees % 360) + 360) % 360 == 90 || ((degrees % 360) + 360) % 360 == 270;
    if (quarter && width != height) {
        vm->machine->fb_width = height;
        vm->machine->fb_height = width;
        aemu_fb_touch(vm->machine);
    }
}

int aemu_vm_log(AemuVm *vm, char *buffer, size_t length) {
    if (!vm || !buffer || length == 0) return 0;
    pthread_mutex_lock(&vm->machine->lock);
    size_t count = vm->machine->log_len;
    if (count > length - 1) {
        memcpy(buffer, vm->machine->log + count - (length - 1), length - 1);
        buffer[length - 1] = 0;
        count = length - 1;
    } else {
        memcpy(buffer, vm->machine->log, count);
        buffer[count] = 0;
    }
    pthread_mutex_unlock(&vm->machine->lock);
    return (int)count;
}

void aemu_vm_clear_log(AemuVm *vm) {
    if (!vm) return;
    pthread_mutex_lock(&vm->machine->lock);
    vm->machine->log_len = 0;
    vm->machine->log[0] = 0;
    pthread_mutex_unlock(&vm->machine->lock);
}

int aemu_vm_audio_rate(AemuVm *vm) { return vm ? vm->machine->audio.rate : 48000; }

int aemu_vm_audio_read(AemuVm *vm, int16_t *frames, int frame_count) {
    if (!vm) return 0;
    return aemu_audio_read(vm->machine, frames, frame_count);
}

int aemu_binder_transaction(AemuVm *vm, const AemuBinderRequest *request, AemuBinderReply *reply) {
    if (!vm || !vm->machine->binder || !request || !reply) return -1;
    memset(reply, 0, sizeof(*reply));
    size_t produced = 0;
    uint32_t reply_code = 0;
    int status = aemu_binder_call(vm->machine->binder, request->handle, request->code,
                                  request->data, request->data_size,
                                  reply->data, sizeof(reply->data), &produced, &reply_code);
    reply->status = status;
    reply->code = reply_code;
    reply->data_size = (uint32_t)produced;
    vm->machine->binder_transactions++;
    return status;
}

int aemu_binder_stats(AemuVm *vm, uint64_t *transactions, uint64_t *nodes) {
    if (!vm) return -1;
    if (transactions) *transactions = vm->machine->binder_transactions;
    if (nodes) *nodes = vm->machine->binder_nodes;
    return 0;
}

void aemu_vm_network_stats(AemuVm *vm, uint64_t *rx_bytes, uint64_t *tx_bytes, uint32_t *ipv4) {
    if (!vm) return;
    if (rx_bytes) *rx_bytes = vm->machine->rx_bytes;
    if (tx_bytes) *tx_bytes = vm->machine->tx_bytes;
    if (ipv4) *ipv4 = vm->machine->guest_ip;
}

void aemu_cpu_snapshot(AemuVm *vm, AemuCpuState *out) {
    if (!vm || !out) return;
    out->pc = vm->machine->cpu.r[15];
    out->cpsr = vm->machine->cpu.cpsr;
    memcpy(out->r, vm->machine->cpu.r, sizeof(out->r));
}
