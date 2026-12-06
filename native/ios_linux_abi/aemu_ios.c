#include "aemu_ios.h"
#include "aemu_syscall.h"

#include <errno.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if !defined(AEMU_NO_UNICORN)
#include <unicorn/unicorn.h>
#endif

#define AEMU_GUEST_BASE 0x10000u
#define AEMU_GUEST_SIZE 0x1000000u
#define AEMU_STACK_TOP 0x800000u
#define AEMU_STACK_SIZE 0x10000u

typedef struct {
    uint32_t entry;
    uint32_t phoff;
    uint16_t phentsize;
    uint16_t phnum;
} ElfInfo;

typedef struct {
    const aemu_callbacks *callbacks;
    uint32_t exit_code;
    int exited;
    int stopped;
    AemuSyscall *syscalls;
} RunContext;

static char g_error[256];
static volatile int g_stop;
static _Atomic(void *) g_active_engine;

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void set_error(const char *message) {
    snprintf(g_error, sizeof(g_error), "%s", message ? message : "unknown error");
}

static void emit_log(const aemu_callbacks *cb, const char *message) {
    if (cb && cb->on_log) cb->on_log(cb->user, message);
}

static void emit_status(const aemu_callbacks *cb, const char *message) {
    if (cb && cb->on_status) cb->on_status(cb->user, message);
}

static void emit_output(const aemu_callbacks *cb, const char *bytes, size_t length) {
    if (cb && cb->on_output) cb->on_output(cb->user, bytes, length);
}

static int parse_elf(const aemu_config *config, ElfInfo *info) {
    const uint8_t *p = config->elf;
    if (!p || config->elf_size < 52) {
        set_error("ELF is too short");
        return AEMU_ERR_ELF;
    }
    if (memcmp(p, "\177ELF", 4) != 0 || p[4] != 1 || p[5] != 1 || p[6] != 1) {
        set_error("not a little-endian ELF32 image");
        return AEMU_ERR_ELF;
    }
    if (rd16(p + 18) != 40) {
        set_error("guest is not ARM");
        return AEMU_ERR_ELF;
    }
    uint16_t type = rd16(p + 16);
    if (type != 2 && type != 3) {
        set_error("ELF is not executable");
        return AEMU_ERR_ELF;
    }
    info->entry = rd32(p + 24);
    info->phoff = rd32(p + 28);
    info->phentsize = rd16(p + 42);
    info->phnum = rd16(p + 44);
    if (info->phentsize < 32 || info->phnum == 0 || info->phnum > 128) {
        set_error("ELF program header table is invalid");
        return AEMU_ERR_ELF;
    }
    if ((uint64_t)info->phoff + (uint64_t)info->phentsize * info->phnum > config->elf_size) {
        set_error("ELF program headers are outside the image");
        return AEMU_ERR_ELF;
    }
    return AEMU_OK;
}

static int load_segments(const aemu_config *config, const ElfInfo *info, uint8_t *memory, size_t memory_size) {
    for (uint16_t i = 0; i < info->phnum; i++) {
        const uint8_t *ph = config->elf + info->phoff + (size_t)i * info->phentsize;
        uint32_t type = rd32(ph);
        if (type != 1) continue;
        uint32_t offset = rd32(ph + 4);
        uint32_t vaddr = rd32(ph + 8);
        uint32_t filesz = rd32(ph + 16);
        uint32_t memsz = rd32(ph + 20);
        if (filesz > memsz) {
            set_error("ELF segment file size exceeds memory size");
            return AEMU_ERR_ELF;
        }
        if ((uint64_t)offset + filesz > config->elf_size) {
            set_error("ELF segment is outside the image");
            return AEMU_ERR_ELF;
        }
        if (vaddr < AEMU_GUEST_BASE || (uint64_t)vaddr + memsz > (uint64_t)AEMU_GUEST_BASE + memory_size) {
            set_error("ELF segment is outside the guest window");
            return AEMU_ERR_MEMORY;
        }
        size_t at = vaddr - AEMU_GUEST_BASE;
        if (filesz) memcpy(memory + at, config->elf + offset, filesz);
        if (memsz > filesz) memset(memory + at + filesz, 0, memsz - filesz);
    }
    return AEMU_OK;
}

#if !defined(AEMU_NO_UNICORN)
typedef struct {
    RunContext *ctx;
    uc_engine *uc;
} UnicornContext;

static int unicorn_read_memory(void *opaque, uint32_t address, void *buffer, size_t length) {
    UnicornContext *uc = (UnicornContext *)opaque;
    return uc_mem_read(uc->uc, address, buffer, length) == UC_ERR_OK ? 0 : -1;
}

static int unicorn_write_memory(void *opaque, uint32_t address, const void *buffer, size_t length) {
    UnicornContext *uc = (UnicornContext *)opaque;
    return uc_mem_write(uc->uc, address, buffer, length) == UC_ERR_OK ? 0 : -1;
}

static void unicorn_interrupt(uc_engine *uc, uint32_t intno, void *opaque) {
    (void)intno;
    UnicornContext *context = (UnicornContext *)opaque;
    uint32_t regs[6] = {0};
    uc_reg_read(uc, UC_ARM_REG_R0, &regs[0]);
    uc_reg_read(uc, UC_ARM_REG_R1, &regs[1]);
    uc_reg_read(uc, UC_ARM_REG_R2, &regs[2]);
    uc_reg_read(uc, UC_ARM_REG_R3, &regs[3]);
    uc_reg_read(uc, UC_ARM_REG_R4, &regs[4]);
    uc_reg_read(uc, UC_ARM_REG_R5, &regs[5]);
    uint32_t number = 0;
    uc_reg_read(uc, UC_ARM_REG_R7, &number);
    uint32_t result = 0;
    uint32_t exit_code = 0;
    if (aemu_syscall_dispatch(context->ctx->syscalls, number, regs[0], regs[1], regs[2],
                              regs[3], regs[4], regs[5], &result, &exit_code)) {
        context->ctx->exit_code = exit_code;
        context->ctx->exited = 1;
        uc_emu_stop(uc);
        return;
    }
    uc_reg_write(uc, UC_ARM_REG_R0, &result);
}

static int run_unicorn(const aemu_config *config, const ElfInfo *info, RunContext *ctx) {
    uc_engine *uc = NULL;
    uc_err error = uc_open(UC_ARCH_ARM, UC_MODE_ARM, &uc);
    if (error != UC_ERR_OK) {
        set_error(uc_strerror(error));
        return AEMU_ERR_CPU;
    }
    if (uc_mem_map(uc, AEMU_GUEST_BASE, AEMU_GUEST_SIZE, UC_PROT_ALL) != UC_ERR_OK) {
        set_error("cannot map guest memory");
        uc_close(uc);
        return AEMU_ERR_MEMORY;
    }
    uint8_t *scratch = (uint8_t *)calloc(1, AEMU_GUEST_SIZE);
    if (!scratch) {
        set_error("out of memory");
        uc_close(uc);
        return AEMU_ERR_MEMORY;
    }
    int loaded = load_segments(config, info, scratch, AEMU_GUEST_SIZE);
    if (loaded == AEMU_OK) {
        if (uc_mem_write(uc, AEMU_GUEST_BASE, scratch, AEMU_GUEST_SIZE) != UC_ERR_OK) {
            set_error("cannot load guest image");
            loaded = AEMU_ERR_MEMORY;
        }
    }
    free(scratch);
    if (loaded != AEMU_OK) {
        uc_close(uc);
        return loaded;
    }

    uint32_t sp = AEMU_STACK_TOP;
    uint32_t lr = 0;
    uc_reg_write(uc, UC_ARM_REG_SP, &sp);
    uc_reg_write(uc, UC_ARM_REG_LR, &lr);

    UnicornContext context = { ctx, uc };
    AemuMemoryOps memory_ops = { &context, unicorn_read_memory, unicorn_write_memory };
    ctx->syscalls = aemu_syscall_create(config->sandbox_root, ctx->callbacks, &memory_ops, config->framebuffer);
    if (!ctx->syscalls) {
        set_error("cannot create the guest syscall layer");
        uc_close(uc);
        return AEMU_ERR_MEMORY;
    }
    uc_hook hook;
    if (uc_hook_add(uc, &hook, UC_HOOK_INTR, unicorn_interrupt, &context, 1, 0) != UC_ERR_OK) {
        set_error("cannot install syscall hook");
        aemu_syscall_destroy(ctx->syscalls);
        ctx->syscalls = NULL;
        uc_close(uc);
        return AEMU_ERR_CPU;
    }

    atomic_store(&g_active_engine, uc);
    emit_status(ctx->callbacks, "jit: unicorn");
    error = uc_emu_start(uc, info->entry, 0, 0, 0);
    atomic_store(&g_active_engine, NULL);
    aemu_syscall_present(ctx->syscalls);
    aemu_syscall_destroy(ctx->syscalls);
    ctx->syscalls = NULL;
    uc_close(uc);
    if (ctx->exited) return (int)ctx->exit_code;
    if (g_stop) return AEMU_ERR_STOPPED;
    set_error(uc_strerror(error));
    return AEMU_ERR_CPU;
}
#endif

static uint32_t arm_ror(uint32_t value, unsigned int amount) {
    amount &= 31;
    if (!amount) return value;
    return (value >> amount) | (value << (32 - amount));
}

static int interpreter_read_memory(void *opaque, uint32_t address, void *buffer, size_t length) {
    const uint8_t *memory = (const uint8_t *)opaque;
    if (address < AEMU_GUEST_BASE || (uint64_t)address + length > (uint64_t)AEMU_GUEST_BASE + AEMU_GUEST_SIZE) {
        return -1;
    }
    memcpy(buffer, memory + (address - AEMU_GUEST_BASE), length);
    return 0;
}

static int interpreter_write_memory(void *opaque, uint32_t address, const void *buffer, size_t length) {
    uint8_t *memory = (uint8_t *)opaque;
    if (address < AEMU_GUEST_BASE || (uint64_t)address + length > (uint64_t)AEMU_GUEST_BASE + AEMU_GUEST_SIZE) {
        return -1;
    }
    memcpy(memory + (address - AEMU_GUEST_BASE), buffer, length);
    return 0;
}

static int run_interpreter(const aemu_config *config, const ElfInfo *info, RunContext *ctx) {
    uint8_t *memory = (uint8_t *)calloc(1, AEMU_GUEST_SIZE);
    if (!memory) {
        set_error("out of memory");
        return AEMU_ERR_MEMORY;
    }
    int loaded = load_segments(config, info, memory, AEMU_GUEST_SIZE);
    if (loaded != AEMU_OK) {
        free(memory);
        return loaded;
    }
    AemuMemoryOps memory_ops = { memory, interpreter_read_memory, interpreter_write_memory };
    ctx->syscalls = aemu_syscall_create(config->sandbox_root, ctx->callbacks, &memory_ops, config->framebuffer);
    if (!ctx->syscalls) {
        set_error("cannot create the guest syscall layer");
        free(memory);
        return AEMU_ERR_MEMORY;
    }

    uint32_t regs[16] = {0};
    regs[15] = info->entry;
    regs[13] = AEMU_STACK_TOP;
    emit_status(ctx->callbacks, "jit: interpreter");

    for (uint64_t steps = 0; steps < 1000000; steps++) {
        if (g_stop) {
            aemu_syscall_destroy(ctx->syscalls);
            ctx->syscalls = NULL;
            free(memory);
            return AEMU_ERR_STOPPED;
        }
        uint32_t pc = regs[15];
        if (pc < AEMU_GUEST_BASE || pc + 4 > AEMU_GUEST_BASE + AEMU_GUEST_SIZE) {
            set_error("guest pc left the image");
            aemu_syscall_destroy(ctx->syscalls);
            ctx->syscalls = NULL;
            free(memory);
            return AEMU_ERR_CPU;
        }
        uint32_t insn = rd32(memory + (pc - AEMU_GUEST_BASE));
        if ((insn & 0x0F000000u) == 0x0F000000u) {
            uint32_t result = 0;
            uint32_t exit_code = 0;
            if (aemu_syscall_dispatch(ctx->syscalls, regs[7], regs[0], regs[1], regs[2],
                                      regs[3], regs[4], regs[5], &result, &exit_code)) {
                ctx->exit_code = exit_code;
                ctx->exited = 1;
                aemu_syscall_present(ctx->syscalls);
                aemu_syscall_destroy(ctx->syscalls);
                ctx->syscalls = NULL;
                free(memory);
                return (int)ctx->exit_code;
            }
            regs[0] = result;
            regs[15] = pc + 4;
            continue;
        }
        if ((insn & 0x0C000000u) == 0x04000000u) {
            int load = (insn & 0x00100000u) != 0;
            int rn = (int)((insn >> 16) & 0xF);
            int rd = (int)((insn >> 12) & 0xF);
            uint32_t offset = insn & 0xFFFu;
            uint32_t base = regs[rn] + (rn == 15 ? 8 : 0);
            uint32_t address = (insn & 0x00800000u) ? base + offset : base - offset;
            if (load) {
                if (interpreter_read_memory(memory, address, &regs[rd], 4) != 0) {
                    set_error("guest load left the image");
                    aemu_syscall_destroy(ctx->syscalls);
                    ctx->syscalls = NULL;
                    free(memory);
                    return AEMU_ERR_MEMORY;
                }
            } else {
                if (interpreter_write_memory(memory, address, &regs[rd], 4) != 0) {
                    set_error("guest store left the image");
                    aemu_syscall_destroy(ctx->syscalls);
                    ctx->syscalls = NULL;
                    free(memory);
                    return AEMU_ERR_MEMORY;
                }
            }
            regs[15] = pc + 4;
            continue;
        }
        if ((insn & 0x0C000000u) == 0 && (insn & 0x02000000u) == 0) {
            int opcode = (int)((insn >> 21) & 0xF);
            int rd = (int)((insn >> 12) & 0xF);
            int rm = (int)(insn & 0xF);
            if (opcode == 13) {
                regs[rd] = regs[rm];
                regs[15] = pc + 4;
                continue;
            }
        }
        if ((insn & 0x0E000000u) == 0x02000000u) {
            int opcode = (int)((insn >> 21) & 0xF);
            int rn = (int)((insn >> 16) & 0xF);
            int rd = (int)((insn >> 12) & 0xF);
            uint32_t immediate = arm_ror(insn & 0xFFu, (unsigned int)((insn >> 8) & 0xF) * 2);
            uint32_t rn_value = regs[rn] + (rn == 15 ? 8 : 0);
            uint32_t value = 0;
            int writes = 1;
            switch (opcode) {
                case 0: value = rn_value & immediate; break;
                case 1: value = rn_value ^ immediate; break;
                case 2: value = rn_value - immediate; break;
                case 4: value = rn_value + immediate; break;
                case 10: value = rn_value - immediate; writes = 0; break;
                case 12: value = rn_value | immediate; break;
                case 13: value = immediate; break;
                case 15: value = ~immediate; break;
                default:
                    set_error("unsupported ARM data-processing opcode");
                    aemu_syscall_destroy(ctx->syscalls);
                    ctx->syscalls = NULL;
                    free(memory);
                    return AEMU_ERR_CPU;
            }
            if (writes) regs[rd] = value;
            regs[15] = pc + 4;
            continue;
        }
        if ((insn & 0x0F000000u) == 0x0A000000u) {
            int32_t offset = (int32_t)(insn & 0x00FFFFFFu);
            if (offset & 0x00800000) offset |= (int32_t)0xFF000000u;
            regs[15] = pc + 8 + (uint32_t)(offset << 2);
            continue;
        }
        set_error("unsupported ARM instruction");
        aemu_syscall_destroy(ctx->syscalls);
        ctx->syscalls = NULL;
        free(memory);
        return AEMU_ERR_CPU;
    }
    set_error("guest instruction limit reached");
    aemu_syscall_destroy(ctx->syscalls);
    ctx->syscalls = NULL;
    free(memory);
    return AEMU_ERR_CPU;
}

int aemu_run(const aemu_config *config, const aemu_callbacks *callbacks) {
    if (!config || !config->elf || config->elf_size == 0) {
        set_error("no ELF supplied");
        return AEMU_ERR_ARGUMENT;
    }
    ElfInfo info;
    int parsed = parse_elf(config, &info);
    if (parsed != AEMU_OK) return parsed;
    if (info.entry < AEMU_GUEST_BASE || info.entry >= AEMU_GUEST_BASE + AEMU_GUEST_SIZE) {
        set_error("entry point is outside the guest window");
        return AEMU_ERR_ELF;
    }

    RunContext ctx = { callbacks, 0, 0, 0, NULL };
    g_stop = 0;
    emit_log(callbacks, "aemu: starting guest");
#if !defined(AEMU_NO_UNICORN)
    if (config->use_jit) return run_unicorn(config, &info, &ctx);
#else
    if (config->use_jit) {
        set_error("Unicorn support is not compiled in");
        return AEMU_ERR_CPU;
    }
#endif
    return run_interpreter(config, &info, &ctx);
}

void aemu_stop(void) {
    g_stop = 1;
#if !defined(AEMU_NO_UNICORN)
    uc_engine *engine = (uc_engine *)atomic_load(&g_active_engine);
    if (engine) uc_emu_stop(engine);
#endif
}

const char *aemu_last_error(void) {
    return g_error;
}
