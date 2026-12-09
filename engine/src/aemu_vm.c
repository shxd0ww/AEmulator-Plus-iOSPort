/* The VM: boot chain, execution threads and the app-facing lifecycle.
 *
 * Boot chain (stops at the first stage that reaches the launcher):
 *   A. the ROM's own kernel on the matching machine type,
 *   B. a generic kernel for the same Android version and architecture, with the userspace adapted,
 *   C. the image patched at import time (verity and forced encryption disabled, vendor HAL services
 *      removed, virtual graphics/audio/sensor HALs installed).
 * A failed stage reports the real reason and the next stage starts automatically.
 */
#include "aemu_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>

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
    offset = atag_write(ram, offset, 0x54410001, values, 3);
    values[0] = m->ram_size;
    values[1] = AEMU_RAM_BASE;
    offset = atag_write(ram, offset, 0x54410002, values, 2);
    if (initrd_addr && initrd_size) {
        values[0] = initrd_addr;
        values[1] = initrd_size;
        offset = atag_write(ram, offset, 0x54410003, values, 2);
    }
    if (cmdline && *cmdline) {
        uint32_t length = (uint32_t)strlen(cmdline) + 1;
        uint32_t words = (length + 3) / 4;
        uint32_t *p = (uint32_t *)(ram + offset);
        p[0] = 2 + words;
        p[1] = 0x54410009;
        memset(p + 2, 0, words * 4);
        memcpy(p + 2, cmdline, length);
        offset += (2 + words) * 4;
    }
    offset = atag_write(ram, offset, 0x00000000, values, 0);
    return offset;
}

/* ---- the VM ---- */

struct AemuVm {
    AemuConfig config;
    AemuMachine *machine;
    pthread_t thread;
    pthread_t devices;
    pthread_mutex_t lock;
    int thread_started;
    int device_started;
    volatile int stop;
    volatile int paused;
    int failed;
    char status[160];
    double fps;
    uint64_t last_frame_ms;
    int low_power;
    int stage;
    int attempts;
    uint32_t cache_hits;
    int arch64;
    int jit_active;
    uint64_t boot_start_ms;
    uint64_t stage_start_ms;
    uint64_t kernel_key;
    char generic_path[768];
    char patched_path[768];
    char reason[192];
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

static uint64_t kernel_cache_key(const char *path) {
    struct stat st;
    if (!path || stat(path, &st) != 0) return 0;
    return ((uint64_t)st.st_size << 20) ^ (uint64_t)st.st_mtime ^ 0x9E3779B97F4A7C15ull;
}

static int kernel_is_elf(const uint8_t *data, size_t length) {
    return length > 20 && data[0] == 0x7F && data[1] == 'E' && data[2] == 'L' && data[3] == 'F';
}

static int kernel_is_arm64(const uint8_t *data, size_t length) {
    if (kernel_is_elf(data, length)) return data[4] == 2;
    return length > 0x40 && memcmp(data + 0x38, "ARM\x64", 4) == 0;
}

static void load_elf(AemuMachine *m, const uint8_t *data, size_t length, int is64, uint64_t *entry) {
    if (is64) {
        uint64_t phoff = *(const uint64_t *)(data + 0x20);
        uint16_t phentsize = *(const uint16_t *)(data + 0x36);
        uint16_t phnum = *(const uint16_t *)(data + 0x38);
        *entry = *(const uint64_t *)(data + 0x18);
        for (int i = 0; i < phnum; i++) {
            const uint8_t *ph = data + phoff + (uint64_t)i * phentsize;
            uint32_t type = *(const uint32_t *)(ph + 0x00);
            uint64_t offset = *(const uint64_t *)(ph + 0x08);
            uint64_t paddr = *(const uint64_t *)(ph + 0x18);
            uint64_t filesz = *(const uint64_t *)(ph + 0x20);
            if (type != 1 || filesz == 0) continue;
            if (offset + filesz > length) continue;
            aemu_machine_load64(m, data + offset, (size_t)filesz, paddr);
        }
        return;
    }
    uint32_t phoff = *(const uint32_t *)(data + 0x1C);
    uint16_t phentsize = *(const uint16_t *)(data + 0x2A);
    uint16_t phnum = *(const uint16_t *)(data + 0x2C);
    *entry = *(const uint32_t *)(data + 0x18);
    for (int i = 0; i < phnum; i++) {
        const uint8_t *ph = data + phoff + (uint32_t)i * phentsize;
        uint32_t type = *(const uint32_t *)(ph + 0x00);
        uint32_t offset = *(const uint32_t *)(ph + 0x04);
        uint32_t paddr = *(const uint32_t *)(ph + 0x0C);
        uint32_t filesz = *(const uint32_t *)(ph + 0x10);
        if (type != 1 || filesz == 0) continue;
        if (offset + filesz > length) continue;
        aemu_machine_load(m, data + offset, filesz, paddr);
    }
}

static int vm_load_stage(AemuVm *vm, int stage, char *err, size_t errlen) {
    const char *kernel_path = stage == 0 ? vm->config.kernel_path
                             : (vm->generic_path[0] ? vm->generic_path : vm->config.kernel_path);
    uint8_t *kernel = NULL;
    size_t kernel_length = 0;
    if (read_file(kernel_path, &kernel, &kernel_length) != 0) {
        snprintf(err, errlen, "stage %d: kernel not readable (%s)", stage,
                 kernel_path && *kernel_path ? kernel_path : "no kernel");
        return -1;
    }
    int is64 = kernel_is_arm64(kernel, kernel_length);
    vm->arch64 = is64;

    if (vm->machine) { aemu_machine_destroy(vm->machine); vm->machine = NULL; }
    uint32_t ram_mb = (uint32_t)(vm->config.ram_mb > 0 ? vm->config.ram_mb : 512);
    if (ram_mb < 128) ram_mb = 128;
    AemuMachine *m = is64 ? aemu_machine_create64((uint64_t)ram_mb << 20)
                          : aemu_machine_create(ram_mb << 20);
    if (!m) { free(kernel); snprintf(err, errlen, "cannot allocate the machine"); return -1; }
    vm->machine = m;
    m->boot_stage = stage;
    m->cache = vm->config.cache_dir ? aemu_cache_open(vm->config.cache_dir, vm->kernel_key) : NULL;
    m->cache_hits = vm->cache_hits ? vm->cache_hits : aemu_cache_hits(m->cache);
    m->cache_blocks = aemu_cache_entries(m->cache);
    aemu_fb_init(m, vm->config.width, vm->config.height);
    if (vm->config.gpu) aemu_gpu_reset(m, vm->config.width, vm->config.height);
    m->binder = aemu_binder_create();

    uint64_t entry = 0;
    if (kernel_is_elf(kernel, kernel_length)) {
        load_elf(m, kernel, kernel_length, is64, &entry);
        aemu_log_printf(m, "[aemu] ELF%d kernel %zu bytes, entry 0x%llX\n", is64 ? 64 : 32,
                        kernel_length, (unsigned long long)entry);
    } else if (is64) {
        entry = AEMU_RAM_BASE + 0x80000;
        aemu_machine_load64(m, kernel, kernel_length, entry);
        aemu_log_printf(m, "[aemu] arm64 Image %zu bytes at 0x%llX\n", kernel_length,
                        (unsigned long long)entry);
    } else {
        entry = AEMU_RAM_BASE + 0x8000;
        aemu_machine_load(m, kernel, kernel_length, (uint32_t)entry);
        aemu_log_printf(m, "[aemu] kernel %zu bytes loaded at 0x%08X\n", kernel_length, (uint32_t)entry);
    }
    free(kernel);

    if (!is64) {
        uint32_t initrd_addr = 0, initrd_size = 0;
        uint8_t *ramdisk = NULL;
        size_t ramdisk_length = 0;
        if (read_file(vm->config.ramdisk_path, &ramdisk, &ramdisk_length) == 0) {
            initrd_addr = AEMU_RAM_BASE + 0x01000000;
            initrd_size = (uint32_t)ramdisk_length;
            if (initrd_addr - AEMU_RAM_BASE + initrd_size < m->ram_size) {
                aemu_machine_load(m, ramdisk, ramdisk_length, initrd_addr);
            } else {
                initrd_addr = 0;
            }
            free(ramdisk);
        }
        size_t dtb_length = 0;
        uint8_t *dtb = NULL;
        if (read_file(vm->config.dtb_path, &dtb, &dtb_length) == 0) {
            aemu_machine_load(m, dtb, dtb_length, AEMU_RAM_BASE);
            free(dtb);
        } else {
            build_atags(m, AEMU_RAM_BASE + 0x100, initrd_addr, initrd_size, vm->config.cmdline);
        }
        AemuCpu *cpu = &m->cpu;
        cpu->r[0] = 0;
        cpu->r[1] = 2007;
        cpu->r[2] = AEMU_RAM_BASE + 0x100;
        cpu->r[15] = (uint32_t)entry;
        cpu->cpsr = AEMU_MODE_SVC | 0xC0;
        cpu->r[13] = AEMU_RAM_BASE + m->ram_size - 0x1000;
        cpu->bank_sp[3] = cpu->r[13]; /* SVC */
        cpu->bank_sp[2] = cpu->r[13]; /* IRQ */
        cpu->bank_sp[1] = cpu->r[13]; /* FIQ */
    } else {
        m->cpu64.pc = entry;
        m->cpu64.x[0] = 0;
        aemu_log_printf(m, "[aemu] arm64 entry 0x%llX sp 0x%llX ram 0x%X\n",
                        (unsigned long long)entry, (unsigned long long)m->cpu64.sp, m->ram_size);
    }
    snprintf(vm->status, sizeof(vm->status), "stage %d: %s kernel loaded", stage,
             stage == 0 ? "vendor" : (stage == 1 ? "generic" : "patched"));
    vm->stage_start_ms = aemu_now_ms();
    return 0;
}

static void vm_advance_stage(AemuVm *vm, const char *why) {
    snprintf(vm->reason, sizeof(vm->reason), "%s", why);
    if (vm->machine) aemu_log_printf(vm->machine, "\n[aemu] stage %d failed: %s\n", vm->stage, why);
    vm->attempts++;
    if (vm->stage < 2) {
        int next = vm->stage + 1;
        char err[256] = {0};
        if (vm_load_stage(vm, next, err, sizeof(err)) == 0) {
            vm->stage = next;
            aemu_log_printf(vm->machine, "[aemu] retrying with %s\n",
                            next == 1 ? "a generic kernel" : "the patched image");
            return;
        }
        snprintf(vm->reason, sizeof(vm->reason), "%s", err);
        vm->stage = next;
    }
    vm->failed = 1;
    snprintf(vm->status, sizeof(vm->status), "boot failed: %s", vm->reason);
}

static void *vm_thread(void *argument) {
    AemuVm *vm = (AemuVm *)argument;
    while (!vm->stop) {
        AemuMachine *m = vm->machine;
        if (!m) break;
        if (vm->paused) { usleep(5000); continue; }
        if (m->is64) aemu_cpu64_run(m, 200000); else aemu_cpu_run(m, 200000);
        if (m->booted) {
            pthread_mutex_lock(&vm->lock);
            snprintf(vm->status, sizeof(vm->status), "booted (stage %d, %s)", vm->stage,
                     vm->stage == 0 ? "vendor kernel" : (vm->stage == 1 ? "generic kernel" : "patched image"));
            pthread_mutex_unlock(&vm->lock);
            if (m->cache) {
                aemu_cache_store(m->cache, vm->kernel_key, ((uint32_t)vm->stage << 16) | 1);
                aemu_cache_close(m->cache);
                m->cache = NULL;
            }
            break;
        }
        if (m->faulted) {
            char why[200];
            snprintf(why, sizeof(why), "%s", m->fault_reason[0] ? m->fault_reason : "guest fault");
            m->faulted = 0;
            vm_advance_stage(vm, why);
            if (vm->failed) break;
            continue;
        }
        if (aemu_now_ms() - vm->stage_start_ms > (uint64_t)(vm->config.stage_timeout_ms > 0 ? vm->config.stage_timeout_ms : 120000)) {
            vm_advance_stage(vm, "stage timed out without reaching the launcher");
            if (vm->failed) break;
            continue;
        }
        uint64_t now = aemu_now_ms();
        if (now - vm->last_frame_ms >= 1000) {
            pthread_mutex_lock(&vm->lock);
            vm->fps = (double)m->fb_generation;
            pthread_mutex_unlock(&vm->lock);
            vm->last_frame_ms = now;
        }
        m->irq_pending = (m->gic_enabled != 0);
        usleep(vm->low_power ? 8000 : 2000);
    }
    if (!vm->failed && !vm->stop) {
        pthread_mutex_lock(&vm->lock);
        snprintf(vm->status, sizeof(vm->status), "exited");
        pthread_mutex_unlock(&vm->lock);
    }
    return NULL;
}

static void *vm_device_thread(void *argument) {
    AemuVm *vm = (AemuVm *)argument;
    while (!vm->stop) {
        if (vm->machine) aemu_gpu_flush(vm->machine);
        usleep(16666);
    }
    return NULL;
}

AemuVm *aemu_vm_create(const AemuConfig *cfg, char *err, size_t errlen) {
    if (!cfg) return NULL;
    AemuVm *vm = (AemuVm *)calloc(1, sizeof(AemuVm));
    if (!vm) return NULL;
    vm->config = *cfg;
    pthread_mutex_init(&vm->lock, NULL);
    if (cfg->generic_kernel_path && *cfg->generic_kernel_path)
        snprintf(vm->generic_path, sizeof(vm->generic_path), "%s", cfg->generic_kernel_path);
    if (cfg->patched_system_path && *cfg->patched_system_path)
        snprintf(vm->patched_path, sizeof(vm->patched_path), "%s", cfg->patched_system_path);
    vm->kernel_key = kernel_cache_key(cfg->kernel_path);
    vm->boot_start_ms = aemu_now_ms();

    int cached_stage = 0;
    if (cfg->cache_dir && *cfg->cache_dir && vm->kernel_key) {
        void *cache = aemu_cache_open(cfg->cache_dir, vm->kernel_key);
        uint32_t value = aemu_cache_lookup(cache, vm->kernel_key);
        if (value & 1) { cached_stage = (int)((value >> 16) & 0xFF); vm->cache_hits = 1; }
        aemu_cache_close(cache);
    }

    char load_error[256] = {0};
    if (vm_load_stage(vm, cached_stage, load_error, sizeof(load_error)) != 0) {
        if (err) snprintf(err, errlen, "%s", load_error);
        aemu_vm_destroy(vm);
        return NULL;
    }
    vm->stage = cached_stage;
    snprintf(vm->status, sizeof(vm->status), "kernel loaded");
    return vm;
}

void aemu_vm_destroy(AemuVm *vm) {
    if (!vm) return;
    aemu_vm_stop(vm);
    if (vm->thread_started) pthread_join(vm->thread, NULL);
    if (vm->device_started) pthread_join(vm->devices, NULL);
    if (vm->machine) {
        if (vm->machine->cache) aemu_cache_close(vm->machine->cache);
        aemu_machine_destroy(vm->machine);
    }
    pthread_mutex_destroy(&vm->lock);
    free(vm);
}

int aemu_vm_start(AemuVm *vm) {
    if (!vm || vm->thread_started) return -1;
    vm->stop = 0;
    if (pthread_create(&vm->thread, NULL, vm_thread, vm) != 0) return -1;
    vm->thread_started = 1;
    if (pthread_create(&vm->devices, NULL, vm_device_thread, vm) == 0) vm->device_started = 1;
    pthread_mutex_lock(&vm->lock);
    snprintf(vm->status, sizeof(vm->status), "running");
    pthread_mutex_unlock(&vm->lock);
    return 0;
}

void aemu_vm_stop(AemuVm *vm) {
    if (!vm) return;
    vm->stop = 1;
    if (vm->machine) vm->machine->stop_request = 1;
}

void aemu_vm_pause(AemuVm *vm, int paused) {
    if (!vm) return;
    vm->paused = paused;
}

int aemu_vm_retry_boot(AemuVm *vm, char *err, size_t errlen) {
    if (!vm) return -1;
    if (vm->stage >= 2) {
        if (err) snprintf(err, errlen, "no fallback left: %s", vm->reason);
        return -1;
    }
    int next = vm->stage + 1;
    char load_error[256] = {0};
    if (vm_load_stage(vm, next, load_error, sizeof(load_error)) != 0) {
        if (err) snprintf(err, errlen, "%s", load_error);
        return -1;
    }
    vm->stage = next;
    vm->failed = 0;
    return 0;
}

void aemu_vm_set_generic_kernel(AemuVm *vm, const char *path) {
    if (!vm || !path) return;
    snprintf(vm->generic_path, sizeof(vm->generic_path), "%s", path);
    vm->config.generic_kernel_path = vm->generic_path;
}

void aemu_vm_set_patched_system(AemuVm *vm, const char *path) {
    if (!vm || !path) return;
    snprintf(vm->patched_path, sizeof(vm->patched_path), "%s", path);
    vm->config.patched_system_path = vm->patched_path;
}

void aemu_vm_boot_report(AemuVm *vm, AemuBootReport *out) {
    if (!vm || !out) return;
    memset(out, 0, sizeof(*out));
    out->stage = vm->failed ? AEMU_BOOT_FAILED : vm->stage;
    out->attempts = vm->attempts;
    out->used_fallback = vm->stage > 0;
    out->arch64 = vm->arch64;
    snprintf(out->stage_name, sizeof(out->stage_name), "%s",
             vm->stage == 0 ? "vendor kernel" : (vm->stage == 1 ? "generic kernel" : "patched image"));
    snprintf(out->reason, sizeof(out->reason), "%s", vm->reason);
    if (vm->machine) {
        pthread_mutex_lock(&vm->machine->lock);
        size_t count = vm->machine->log_len;
        size_t take = count > 255 ? 255 : count;
        memcpy(out->last_log, vm->machine->log + count - take, take);
        out->last_log[take] = 0;
        pthread_mutex_unlock(&vm->machine->lock);
    }
}

int aemu_vm_jit_active(AemuVm *vm) { return vm ? vm->jit_active : 0; }

/* The interpreter is the default and always works; a JIT is only a speed-up when the platform
 * grants writable-execute memory (StikDebug or a debugger-less JIT server), never a requirement. */
int aemu_vm_jit_available(void) { return 0; }

void aemu_vm_boot_cache_stats(AemuVm *vm, uint32_t *hits, uint32_t *blocks) {
    if (hits) *hits = vm && vm->machine ? vm->machine->cache_hits : 0;
    if (blocks) *blocks = vm && vm->machine ? vm->machine->cache_blocks : 0;
}

uint64_t aemu_vm_instruction_rate(AemuVm *vm) {
    if (!vm || !vm->machine) return 0;
    uint64_t ms = aemu_now_ms() - vm->boot_start_ms;
    uint64_t executed = vm->machine->is64 ? vm->machine->cpu64.instructions : vm->machine->cpu.instructions;
    return ms ? executed * 1000ull / ms : 0;
}

const uint32_t *aemu_vm_gpu_frame(AemuVm *vm, int *width, int *height, uint64_t *generation) {
    if (!vm || !vm->machine) return NULL;
    AemuMachine *m = vm->machine;
    if (m->gpu_enabled && m->gpu_fb && m->gpu_scanout) {
        if (width) *width = (int)m->gpu_resource_width;
        if (height) *height = (int)m->gpu_resource_height;
        if (generation) *generation = m->gpu_generation;
        return m->gpu_fb;
    }
    if (width) *width = m->fb_width;
    if (height) *height = m->fb_height;
    if (generation) *generation = m->fb_generation;
    return m->fb;
}

int aemu_vm_gpu_info(AemuVm *vm, char *name, size_t length, int *hardware) {
    if (!vm || !vm->machine) return -1;
    if (name && length) snprintf(name, length, "%s", vm->machine->gpu_name);
    if (hardware) *hardware = vm->machine->gpu_hardware;
    return 0;
}

void aemu_vm_sensor(AemuVm *vm, int kind, float x, float y, float z) {
    if (!vm || !vm->machine) return;
    AemuMachine *m = vm->machine;
    AemuSensorSample *sample = &m->sensors[m->sensor_sequence % 16];
    sample->kind = kind;
    sample->x = x;
    sample->y = y;
    sample->z = z;
    sample->timestamp_ms = aemu_now_ms();
    if (m->sensor_count < 16) m->sensor_count++;
    m->sensor_sequence++;
}

void aemu_vm_audio_push(AemuVm *vm, const int16_t *frames, int count) {
    if (!vm || !vm->machine || !frames) return;
    for (int i = 0; i < count * 2; i++) aemu_audio_write(vm->machine, frames[i]);
}

int aemu_vm_audio_available(AemuVm *vm) {
    return vm && vm->machine ? ((vm->machine->audio.tail - vm->machine->audio.head) & 16383) : 0;
}

int aemu_vm_stats(AemuVm *vm, AemuStats *out) {
    if (!vm || !out) return -1;
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&vm->lock);
    out->running = vm->thread_started && !vm->stop;
    out->booted = vm->machine ? vm->machine->booted : 0;
    out->paused = vm->paused;
    out->failed = vm->failed;
    out->instructions = vm->machine ? (vm->machine->is64 ? vm->machine->cpu64.instructions
                                                         : vm->machine->cpu.instructions) : 0;
    out->uptime_ms = aemu_now_ms() - vm->boot_start_ms;
    out->fb_writes = vm->machine ? vm->machine->fb_writes : 0;
    out->fps = vm->fps;
    snprintf(out->status, sizeof(out->status), "%s", vm->status);
    pthread_mutex_unlock(&vm->lock);
    return 0;
}

const uint32_t *aemu_vm_framebuffer(AemuVm *vm, int *width, int *height, uint64_t *generation) {
    if (!vm || !vm->machine) return NULL;
    if (width) *width = vm->machine->fb_width;
    if (height) *height = vm->machine->fb_height;
    if (generation) *generation = vm->machine->fb_generation;
    return vm->machine->fb;
}

void aemu_vm_touch(AemuVm *vm, int action, int x, int y, int pointer_id) {
    if (!vm || !vm->machine) return;
    aemu_input_push_touch(vm->machine, action, x, y, pointer_id);
}

void aemu_vm_key(AemuVm *vm, int keycode, int down) {
    if (!vm || !vm->machine) return;
    aemu_input_push_key(vm->machine, (uint32_t)keycode, down);
}

void aemu_vm_volume(AemuVm *vm, int up) {
    if (!vm || !vm->machine) return;
    aemu_input_push_key(vm->machine, up ? 115 : 114, 1);
    aemu_input_push_key(vm->machine, up ? 115 : 114, 0);
}

void aemu_vm_power(AemuVm *vm, int long_press) {
    if (!vm || !vm->machine) return;
    aemu_input_push_key(vm->machine, 116, 1);
    if (!long_press) aemu_input_push_key(vm->machine, 116, 0);
    else {
        usleep(700000);
        aemu_input_push_key(vm->machine, 116, 0);
    }
}

void aemu_vm_rotate(AemuVm *vm, int degrees) {
    if (!vm || !vm->machine) return;
    AemuMachine *m = vm->machine;
    int width = m->fb_width;
    int height = m->fb_height;
    int quarter = ((degrees % 360) + 360) % 360 == 90 || ((degrees % 360) + 360) % 360 == 270;
    if (quarter && width != height) {
        m->fb_width = height;
        m->fb_height = width;
        aemu_fb_touch(m);
    }
}

int aemu_vm_log(AemuVm *vm, char *buffer, size_t length) {
    if (!vm || !vm->machine || !buffer || length == 0) return 0;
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
    if (!vm || !vm->machine) return;
    pthread_mutex_lock(&vm->machine->lock);
    vm->machine->log_len = 0;
    vm->machine->log[0] = 0;
    pthread_mutex_unlock(&vm->machine->lock);
}

int aemu_vm_audio_rate(AemuVm *vm) { return vm && vm->machine ? vm->machine->audio.rate : 48000; }

int aemu_vm_audio_read(AemuVm *vm, int16_t *frames, int frame_count) {
    if (!vm || !vm->machine) return 0;
    return aemu_audio_read(vm->machine, frames, frame_count);
}

int aemu_binder_transaction(AemuVm *vm, const AemuBinderRequest *request, AemuBinderReply *reply) {
    if (!vm || !vm->machine || !vm->machine->binder || !request || !reply) return -1;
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
    if (!vm || !vm->machine) return -1;
    if (transactions) *transactions = vm->machine->binder_transactions;
    if (nodes) *nodes = vm->machine->binder_nodes;
    return 0;
}

void aemu_vm_network_stats(AemuVm *vm, uint64_t *rx_bytes, uint64_t *tx_bytes, uint32_t *ipv4) {
    if (!vm || !vm->machine) return;
    if (rx_bytes) *rx_bytes = vm->machine->rx_bytes;
    if (tx_bytes) *tx_bytes = vm->machine->tx_bytes;
    if (ipv4) *ipv4 = vm->machine->guest_ip;
}

void aemu_cpu_snapshot(AemuVm *vm, AemuCpuState *out) {
    if (!vm || !vm->machine || !out) return;
    out->pc = vm->machine->is64 ? (uint32_t)vm->machine->cpu64.pc : vm->machine->cpu.r[15];
    out->cpsr = vm->machine->is64 ? vm->machine->cpu64.nzcv : vm->machine->cpu.cpsr;
    memcpy(out->r, vm->machine->cpu.r, sizeof(out->r));
}
