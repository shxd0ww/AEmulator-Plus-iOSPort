/* ARMv7-A interpreter and MMU. This is the engine core the iOS app runs: a real instruction
 * interpreter (ARM, Thumb and the common Thumb-2 encodings) with a short-descriptor MMU, banked
 * registers, exception vectors and the CP15 registers a kernel touches early in boot. */
#include "aemu_internal.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>

#define N_BIT 0x80000000u
#define Z_BIT 0x40000000u
#define C_BIT 0x20000000u
#define V_BIT 0x10000000u
#define T_BIT 0x00000020u
#define FLAG_MASK (N_BIT | Z_BIT | C_BIT | V_BIT)

static int mode_index(uint32_t mode) {
    switch (mode & 0x1Fu) {
    case AEMU_MODE_FIQ: return 1;
    case AEMU_MODE_IRQ: return 2;
    case AEMU_MODE_SVC: return 3;
    case AEMU_MODE_ABT: return 4;
    case AEMU_MODE_UND: return 5;
    default: return 0;
    }
}

static uint32_t reg_get(AemuCpu *c, int index) {
    if (index == 15) return c->r[15];
    int mi = mode_index(c->cpsr);
    if (index == 13 && mi) return c->bank_sp[mi];
    if (index == 14 && mi) return c->bank_lr[mi];
    return c->r[index];
}

static void reg_set(AemuCpu *c, int index, uint32_t value) {
    if (index == 15) { c->r[15] = value; return; }
    int mi = mode_index(c->cpsr);
    if (index == 13 && mi) { c->bank_sp[mi] = value; return; }
    if (index == 14 && mi) { c->bank_lr[mi] = value; return; }
    c->r[index] = value;
}

void aemu_cpu_reset(AemuMachine *m, uint32_t pc) {
    memset(&m->cpu, 0, sizeof(m->cpu));
    m->cpu.cpsr = AEMU_MODE_SVC | 0xC0;
    m->cpu.r[15] = pc;
    m->cpu.sctlr = 0;
    m->cpu.cntfrq = 24000000;
    m->cpu.dacr = 0xFFFFFFFF;
}

/* ---- bus ---- */

uint32_t aemu_bus_read(AemuMachine *m, uint32_t pa, int size, int *fault) {
    if (pa >= AEMU_RAM_BASE && pa < AEMU_RAM_BASE + m->ram_size) {
        uint32_t offset = pa - AEMU_RAM_BASE;
        if (size == 1) return m->ram[offset];
        if (size == 2) return m->ram[offset] | (m->ram[offset + 1] << 8);
        return (uint32_t)m->ram[offset] | ((uint32_t)m->ram[offset + 1] << 8) |
               ((uint32_t)m->ram[offset + 2] << 16) | ((uint32_t)m->ram[offset + 3] << 24);
    }
    if (pa >= AEMU_UART_BASE && pa < AEMU_UART_BASE + 0x1000) {
        uint32_t reg = pa - AEMU_UART_BASE;
        if (reg == 0x18) return 0x90; /* FR: TX empty + RX empty */
        if (reg == 0x30) return m->uart_cr;
        if (reg == 0x24) return m->uart_ibrd;
        if (reg == 0x28) return m->uart_fbrd;
        if (reg == 0x2C) return m->uart_lcr_h;
        return 0;
    }
    if (pa >= AEMU_GIC_DIST_BASE && pa < AEMU_GIC_CPU_BASE + 0x1000) {
        uint32_t reg = pa & 0xFFFF;
        if (pa >= AEMU_GIC_CPU_BASE) {
            if (reg == 0x0C) { /* IAR */
                for (int i = 0; i < 32; i++) {
                    if ((m->gic_pending & m->gic_enabled) & (1u << i)) {
                        m->gic_pending &= ~(1u << i);
                        return (uint32_t)i;
                    }
                }
                return 1023;
            }
            if (reg == 0x00) return 1;
            return 0;
        }
        if (reg == 0x100) return m->gic_enabled;
        if (reg == 0x200) return m->gic_pending;
        return 0;
    }
    if (pa >= AEMU_GPU_BASE && pa < AEMU_GPU_BASE + 0x1000) {
        return aemu_gpu_read(m, pa - AEMU_GPU_BASE);
    }
    if (pa >= AEMU_MAILBOX_BASE && pa < AEMU_MAILBOX_BASE + 0x1000) {
        return (uint32_t)m->booted;
    }
    if (pa >= AEMU_SENSOR_BASE && pa < AEMU_SENSOR_BASE + 0x1000) {
        uint32_t reg = (pa - AEMU_SENSOR_BASE) & 0xFFF;
        if (reg == 0x00) return (uint32_t)m->sensor_count;
        if (reg == 0x04) return m->sensor_sequence;
        if (m->sensor_sequence == 0) return 0;
        AemuSensorSample *sample = &m->sensors[(m->sensor_sequence - 1) % 16];
        if (reg == 0x08) return (uint32_t)sample->kind;
        if (reg == 0x0C) return (uint32_t)(int32_t)(sample->x * 1000.0f);
        if (reg == 0x10) return (uint32_t)(int32_t)(sample->y * 1000.0f);
        if (reg == 0x14) return (uint32_t)(int32_t)(sample->z * 1000.0f);
        return 0;
    }
    if (pa >= AEMU_FB_BASE && pa < AEMU_FB_BASE + 0x01000000) {
        uint32_t offset = (pa - AEMU_FB_BASE) & ~3u;
        uint32_t limit = (uint32_t)(m->fb_width * m->fb_height * 4);
        if (m->fb && offset + 4 <= limit) return m->fb[offset / 4];
        return 0;
    }
    if (pa >= AEMU_INPUT_BASE && pa < AEMU_INPUT_BASE + 0x1000) {
        uint32_t reg = pa - AEMU_INPUT_BASE;
        if (reg == 0x00) {
            return (uint32_t)((m->input.key_tail - m->input.key_head) & 255) * 2 +
                   (uint32_t)((m->input.rx_tail[0] - m->input.rx_head[0]) & 4095);
        }
        if (reg == 0x04) { /* pop one event word: key (high bit = down) or touch packet */
            if (m->input.key_head != m->input.key_tail) {
                uint32_t value = m->input.keys[m->input.key_head & 255];
                m->input.key_head++;
                return value;
            }
            if (m->input.rx_head[0] != m->input.rx_tail[0]) {
                uint32_t value = m->input.rx[0][m->input.rx_head[0] & 4095];
                m->input.rx_head[0]++;
                return value;
            }
            return 0xFFFFFFFFu;
        }
        return 0;
    }
    if (pa >= AEMU_AUDIO_BASE && pa < AEMU_AUDIO_BASE + 0x1000) {
        uint32_t reg = pa - AEMU_AUDIO_BASE;
        if (reg == 0x00) return (uint32_t)((m->audio.tail - m->audio.head) & 16383);
        if (reg == 0x04) {
            int count = (m->audio.tail - m->audio.head) & 16383;
            if (count == 0) return 0;
            uint32_t value = (uint16_t)m->audio.ring[m->audio.head & 16383];
            m->audio.head++;
            return value;
        }
        return 0;
    }
    if (pa >= AEMU_VIRTIO_BASE && pa < AEMU_VIRTIO_BASE + 32 * AEMU_VIRTIO_STRIDE) {
        uint32_t reg = (pa - AEMU_VIRTIO_BASE) % AEMU_VIRTIO_STRIDE;
        switch (reg) {
        case 0x000: return 0x74726976; /* "virt" */
        case 0x004: return 2;          /* modern virtio-mmio */
        case 0x008: return 1;          /* network device */
        case 0x00c: return 0x1AF4;
        case 0x010: return 0x1;        /* VIRTIO_NET_F_MAC */
        case 0x034: return 16;
        case 0x044: return m->queue_ready[m->queue_sel & 1] ? 1 : 0;
        case 0x060: return m->virtio_irq_status;
        case 0x070: return m->virtio_status;
        case 0x100: return 0x02; /* MAC octet 0 */
        case 0x101: return 0x00;
        case 0x102: return 0x00;
        case 0x103: return 0xA3;
        case 0x104: return 0x00;
        case 0x105: return 0x01;
        default: return 0;
        }
    }
    if (pa >= AEMU_BINDER_BASE && pa < AEMU_BINDER_BASE + 0x1000) {
        return 0;
    }
    if (fault) *fault = 1;
    return 0;
}

void aemu_bus_write(AemuMachine *m, uint32_t pa, int size, uint32_t value, int *fault) {
    if (pa >= AEMU_RAM_BASE && pa < AEMU_RAM_BASE + m->ram_size) {
        uint32_t offset = pa - AEMU_RAM_BASE;
        if (size == 1) { m->ram[offset] = (uint8_t)value; return; }
        if (size == 2) {
            m->ram[offset] = (uint8_t)value;
            m->ram[offset + 1] = (uint8_t)(value >> 8);
            return;
        }
        m->ram[offset] = (uint8_t)value;
        m->ram[offset + 1] = (uint8_t)(value >> 8);
        m->ram[offset + 2] = (uint8_t)(value >> 16);
        m->ram[offset + 3] = (uint8_t)(value >> 24);
        return;
    }
    if (pa >= AEMU_UART_BASE && pa < AEMU_UART_BASE + 0x1000) {
        uint32_t reg = pa - AEMU_UART_BASE;
        if (reg == 0x00) { aemu_uart_putc(m, (char)(value & 0xFF)); return; }
        if (reg == 0x30) { m->uart_cr = value; return; }
        if (reg == 0x24) { m->uart_ibrd = value; return; }
        if (reg == 0x28) { m->uart_fbrd = value; return; }
        if (reg == 0x2C) { m->uart_lcr_h = value; return; }
        if (reg == 0x38) { m->uart_imsc = value; return; }
        if (reg == 0x44) { m->gic_pending &= ~(1u << 1); return; }
        return;
    }
    if (pa >= AEMU_GIC_DIST_BASE && pa < AEMU_GIC_CPU_BASE + 0x1000) {
        uint32_t reg = pa & 0xFFFF;
        if (pa >= AEMU_GIC_CPU_BASE) {
            if (reg == 0x10) { /* EOIR */ return; }
            return;
        }
        if (reg == 0x100) { m->gic_enabled |= value; return; }
        if (reg == 0x180) { m->gic_enabled &= ~value; return; }
        if (reg == 0x200) { m->gic_pending |= value; return; }
        if (reg == 0x280) { m->gic_pending &= ~value; return; }
        return;
    }
    if (pa >= AEMU_GPU_BASE && pa < AEMU_GPU_BASE + 0x1000) {
        aemu_gpu_write(m, pa - AEMU_GPU_BASE, value);
        return;
    }
    if (pa >= AEMU_MAILBOX_BASE && pa < AEMU_MAILBOX_BASE + 0x1000) {
        if (value == 0x424F4F54u) { /* "BOOT" */
            if (!m->booted) {
                m->booted = 1;
                aemu_log_printf(m, "[aemu] guest reached the launcher (fb writes %llu)\n",
                                (unsigned long long)m->fb_writes);
            }
        } else if (value == 0x50414E49u) { /* "PANIC" */
            snprintf(m->fault_reason, sizeof(m->fault_reason), "guest reported a kernel panic");
            m->faulted = 1;
        }
        return;
    }
    if (pa >= AEMU_FB_BASE && pa < AEMU_FB_BASE + 0x01000000) {
        uint32_t offset = (pa - AEMU_FB_BASE) & ~3u;
        uint32_t limit = (uint32_t)(m->fb_width * m->fb_height * 4);
        if (m->fb && offset + 4 <= limit) {
            m->fb[offset / 4] = value;
            m->fb_writes++;
            if ((offset & 0xFFF) == 0) { m->fb_generation++; m->fb_dirty = 1; }
        }
        return;
    }
    if (pa >= AEMU_INPUT_BASE && pa < AEMU_INPUT_BASE + 0x1000) {
        return;
    }
    if (pa >= AEMU_AUDIO_BASE && pa < AEMU_AUDIO_BASE + 0x1000) {
        uint32_t reg = pa - AEMU_AUDIO_BASE;
        if (reg == 0x04) { aemu_audio_write(m, (int16_t)(value & 0xFFFF)); return; }
        return;
    }
    if (pa >= AEMU_VIRTIO_BASE && pa < AEMU_VIRTIO_BASE + 32 * AEMU_VIRTIO_STRIDE) {
        uint32_t reg = (pa - AEMU_VIRTIO_BASE) % AEMU_VIRTIO_STRIDE;
        switch (reg) {
        case 0x014: break;
        case 0x020: break;
        case 0x030: m->queue_sel = value; break;
        case 0x038: m->queue_num[m->queue_sel & 1] = value; break;
        case 0x044: m->queue_ready[m->queue_sel & 1] = value; break;
        case 0x050: aemu_net_notify(m, value); break;
        case 0x064: m->virtio_irq_status &= ~value; break;
        case 0x070: m->virtio_status = value; if (value == 0) aemu_net_reset(m); break;
        case 0x080: m->desc[m->queue_sel & 1] = (m->desc[m->queue_sel & 1] & 0xFFFFFFFF00000000ull) | value; break;
        case 0x084: m->desc[m->queue_sel & 1] = (m->desc[m->queue_sel & 1] & 0xFFFFFFFFull) | ((uint64_t)value << 32); break;
        case 0x090: m->avail[m->queue_sel & 1] = (m->avail[m->queue_sel & 1] & 0xFFFFFFFF00000000ull) | value; break;
        case 0x094: m->avail[m->queue_sel & 1] = (m->avail[m->queue_sel & 1] & 0xFFFFFFFFull) | ((uint64_t)value << 32); break;
        case 0x0A0: m->used[m->queue_sel & 1] = (m->used[m->queue_sel & 1] & 0xFFFFFFFF00000000ull) | value; break;
        case 0x0A4: m->used[m->queue_sel & 1] = (m->used[m->queue_sel & 1] & 0xFFFFFFFFull) | ((uint64_t)value << 32); break;
        default: break;
        }
        return;
    }
    if (pa >= AEMU_BINDER_BASE && pa < AEMU_BINDER_BASE + 0x1000) {
        return;
    }
    if (fault) *fault = 1;
}

/* ---- MMU ---- */

static uint32_t phys32(AemuMachine *m, uint32_t pa) {
    int fault = 0;
    return aemu_bus_read(m, pa, 4, &fault);
}

int aemu_mmu_translate(AemuMachine *m, uint32_t va, int write, uint32_t *pa) {
    AemuCpu *c = &m->cpu;
    if (!(c->sctlr & 1)) { *pa = va; return 1; }
    uint32_t index = (va >> 12) & 0xFF;
    AemuTlbEntry *entry = &c->tlb[index];
    if (entry->valid && va >= entry->va && va < entry->va + entry->size) {
        *pa = entry->pa + (va - entry->va);
        return 1;
    }
    uint32_t ttbr = (va & 0x80000000u) ? c->ttbr1 : c->ttbr0;
    uint32_t l1_addr = (ttbr & 0xFFFFC000u) | ((va >> 20) & 0xFFFu) * 4;
    uint32_t l1 = phys32(m, l1_addr);
    if ((l1 & 3) == 2) { /* section */
        *pa = (l1 & 0xFFF00000u) | (va & 0x000FFFFFu);
        entry->valid = 1; entry->va = va & 0xFFF00000u; entry->pa = *pa & 0xFFF00000u; entry->size = 0x100000;
        return 1;
    }
    if ((l1 & 3) == 1) { /* coarse page table */
        uint32_t l2_addr = (l1 & 0xFFFFFC00u) | ((va >> 12) & 0xFFu) * 4;
        uint32_t l2 = phys32(m, l2_addr);
        if ((l2 & 3) == 1) { /* small page 4K */
            *pa = (l2 & 0xFFFFF000u) | (va & 0xFFFu);
            entry->valid = 1; entry->va = va & 0xFFFFF000u; entry->pa = *pa & 0xFFFFF000u; entry->size = 0x1000;
            return 1;
        }
        if ((l2 & 3) == 2) { /* large page 64K */
            *pa = (l2 & 0xFFFF0000u) | (va & 0xFFFFu);
            entry->valid = 1; entry->va = va & 0xFFFF0000u; entry->pa = *pa & 0xFFFF0000u; entry->size = 0x10000;
            return 1;
        }
    }
    (void)write;
    return 0;
}

static uint32_t read_mem(AemuMachine *m, uint32_t va, int size) {
    uint32_t pa;
    int fault = 0;
    if (!aemu_mmu_translate(m, va, 0, &pa)) {
        m->faulted = 1;
        snprintf(m->fault_reason, sizeof(m->fault_reason), "data abort at 0x%08X (no mapping)", va);
        return 0;
    }
    uint32_t value = aemu_bus_read(m, pa, size, &fault);
    if (fault) {
        m->faulted = 1;
        snprintf(m->fault_reason, sizeof(m->fault_reason), "bus error at 0x%08X", pa);
        return 0;
    }
    return value;
}

static void write_mem(AemuMachine *m, uint32_t va, int size, uint32_t value) {
    uint32_t pa;
    int fault = 0;
    if (!aemu_mmu_translate(m, va, 1, &pa)) {
        m->faulted = 1;
        snprintf(m->fault_reason, sizeof(m->fault_reason), "data abort at 0x%08X (no mapping)", va);
        return;
    }
    aemu_bus_write(m, pa, size, value, &fault);
    if (fault) {
        m->faulted = 1;
        snprintf(m->fault_reason, sizeof(m->fault_reason), "bus error at 0x%08X", pa);
    }
}

/* ---- helpers ---- */

static int condition_passed(AemuCpu *c, int cond) {
    int n = (c->cpsr & N_BIT) != 0;
    int z = (c->cpsr & Z_BIT) != 0;
    int cv = (c->cpsr & C_BIT) != 0;
    int v = (c->cpsr & V_BIT) != 0;
    switch (cond) {
    case 0: return z;
    case 1: return !z;
    case 2: return cv;
    case 3: return !cv;
    case 4: return n;
    case 5: return !n;
    case 6: return v;
    case 7: return !v;
    case 8: return cv && !z;
    case 9: return !cv || z;
    case 10: return n == v;
    case 11: return n != v;
    case 12: return !z && n == v;
    case 13: return z || n != v;
    case 14: return 1;
    default: return 1;
    }
}

static uint32_t shift_value(uint32_t value, int type, uint32_t amount, int *carry) {
    switch (type) {
    case 0: /* LSL */
        if (amount == 0) return value;
        if (amount < 32) { if (carry) *carry = (value >> (32 - amount)) & 1; return value << amount; }
        if (amount == 32) { if (carry) *carry = value & 1; return 0; }
        if (carry) *carry = 0;
        return 0;
    case 1: /* LSR */
        if (amount == 0) return value;
        if (amount < 32) { if (carry) *carry = (value >> (amount - 1)) & 1; return value >> amount; }
        if (amount == 32) { if (carry) *carry = (value >> 31) & 1; return 0; }
        if (carry) *carry = 0;
        return 0;
    case 2: /* ASR */
        if (amount == 0) return value;
        if (amount < 32) {
            if (carry) *carry = (value >> (amount - 1)) & 1;
            return (uint32_t)((int32_t)value >> amount);
        }
        if (carry) *carry = (value >> 31) & 1;
        return (value & N_BIT) ? 0xFFFFFFFFu : 0;
    default: /* ROR */
        if (amount == 0) {
            if (carry) *carry = (value >> 31) & 1;
            return value;
        }
        amount &= 31;
        if (amount == 0) { if (carry) *carry = (value >> 31) & 1; return value; }
        if (carry) *carry = (value >> (amount - 1)) & 1;
        return (value >> amount) | (value << (32 - amount));
    }
}

static uint32_t operand2(AemuMachine *m, uint32_t insn, int *carry) {
    AemuCpu *c = &m->cpu;
    if (insn & (1u << 25)) {
        uint32_t imm = insn & 0xFF;
        uint32_t rotate = ((insn >> 8) & 0xF) * 2;
        if (rotate) imm = (imm >> rotate) | (imm << (32 - rotate));
        return imm;
    }
    uint32_t rm = reg_get(c, insn & 0xF);
    int type = (insn >> 5) & 3;
    uint32_t amount;
    if (insn & (1u << 4)) {
        uint32_t rs = reg_get(c, (insn >> 8) & 0xF);
        amount = rs & 0xFF;
        if (amount == 0) return rm;
    } else {
        amount = (insn >> 7) & 0x1F;
        if (amount == 0 && type != 0) {
            if (type == 3) { /* RRX */
                uint32_t result = (rm >> 1) | ((c->cpsr & C_BIT) ? 0x80000000u : 0);
                if (carry) *carry = rm & 1;
                return result;
            }
            amount = 32;
        }
    }
    return shift_value(rm, type, amount, carry);
}

static void set_nz(AemuCpu *c, uint32_t value) {
    c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT)) | (value & N_BIT) | (value == 0 ? Z_BIT : 0);
}

static uint32_t add_carry(AemuCpu *c, uint32_t a, uint32_t b, uint32_t carry_in, int set_flags) {
    uint64_t sum = (uint64_t)a + b + carry_in;
    uint32_t result = (uint32_t)sum;
    if (set_flags) {
        int overflow = (~(a ^ b) & (a ^ result) & N_BIT) != 0;
        c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT | V_BIT)) |
                  (result & N_BIT) | (result == 0 ? Z_BIT : 0) |
                  (sum > 0xFFFFFFFFull ? C_BIT : 0) | (overflow ? V_BIT : 0);
    }
    return result;
}

static uint32_t sub_carry(AemuCpu *c, uint32_t a, uint32_t b, uint32_t carry_in, int set_flags) {
    uint64_t diff = (uint64_t)a - b - (carry_in ? 0 : 1);
    uint32_t result = (uint32_t)diff;
    if (set_flags) {
        int overflow = ((a ^ b) & (a ^ result) & N_BIT) != 0;
        c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT | V_BIT)) |
                  (result & N_BIT) | (result == 0 ? Z_BIT : 0) |
                  ((uint64_t)a >= (uint64_t)b + (carry_in ? 0 : 1) ? C_BIT : 0) |
                  (overflow ? V_BIT : 0);
    }
    return result;
}

static void raise_exception(AemuMachine *m, int vector, int mode) {
    AemuCpu *c = &m->cpu;
    int mi = mode_index(mode);
    c->spsr[mi] = c->cpsr;
    uint32_t return_pc = c->r[15];
    reg_set(c, 14, return_pc);
    c->cpsr = (c->cpsr & ~0x3Fu) | (uint32_t)mode | 0x80;
    if (mode == AEMU_MODE_IRQ) c->cpsr |= 0x40;
    uint32_t base = (c->sctlr & 0x2000) ? c->vbar : 0;
    c->r[15] = base + (uint32_t)vector;
}

/* ---- ARM ---- */

static void arm_execute(AemuMachine *m, uint32_t insn) {
    AemuCpu *c = &m->cpu;
    int cond = (insn >> 28) & 0xF;
    if (cond == 0xF) {
        /* unconditional space: BLX immediate and barriers */
        if (((insn >> 25) & 7) == 5) {
            int32_t offset = (int32_t)(insn & 0xFFFFFF);
            if (offset & 0x800000) offset |= 0xFF000000;
            uint32_t target = c->r[15] + 8 + (uint32_t)(offset << 2) + ((insn >> 24) & 1);
            c->cpsr &= ~T_BIT;
            reg_set(c, 14, c->r[15] + 4);
            c->r[15] = target;
            return;
        }
        c->r[15] += 4;
        return;
    }
    if (!condition_passed(c, cond)) { c->r[15] += 4; return; }

    uint32_t op = (insn >> 25) & 7;

    if (op == 0 || op == 1) {
        /* multiply / swap / extra load-store / data processing */
        uint32_t bits7_4 = (insn >> 4) & 0xF;
        if (op == 0 && bits7_4 == 9) {
            uint32_t rm = reg_get(c, insn & 0xF);
            uint32_t rs = reg_get(c, (insn >> 8) & 0xF);
            uint32_t rn = reg_get(c, (insn >> 12) & 0xF);
            uint32_t rd = (insn >> 16) & 0xF;
            if (((insn >> 21) & 0xF) == 0) { /* MUL / MLA */
                uint32_t result = rm * rs + (((insn >> 21) & 1) ? rn : 0);
                reg_set(c, (int)rd, result);
                if (insn & (1u << 20)) set_nz(c, result);
            } else if (((insn >> 21) & 0xF) == 8 || ((insn >> 21) & 0xF) == 9 ||
                       ((insn >> 21) & 0xF) == 10 || ((insn >> 21) & 0xF) == 11) {
                int is_signed = ((insn >> 22) & 1) != 0;
                int accumulate = ((insn >> 21) & 1) != 0;
                uint64_t result;
                if (is_signed) {
                    int64_t a = (int64_t)(int32_t)rm * (int64_t)(int32_t)rs;
                    int64_t acc = accumulate ? ((int64_t)reg_get(c, (int)rd) << 32) | reg_get(c, (int)rn) : 0;
                    result = (uint64_t)(a + acc);
                } else {
                    uint64_t a = (uint64_t)rm * (uint64_t)rs;
                    uint64_t acc = accumulate ? ((uint64_t)reg_get(c, (int)rd) << 32) | reg_get(c, (int)rn) : 0;
                    result = a + acc;
                }
                reg_set(c, (int)rn, (uint32_t)result);
                reg_set(c, (int)rd, (uint32_t)(result >> 32));
                if (insn & (1u << 20)) {
                    c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT)) |
                              ((uint32_t)(result >> 32) & N_BIT) |
                              (result == 0 ? Z_BIT : 0);
                }
            } else if (((insn >> 21) & 0xF) == 2) { /* SWP */
                uint32_t addr = rn;
                uint32_t value = read_mem(m, addr, 4);
                write_mem(m, addr, 4, rm);
                reg_set(c, (int)rd, value);
            }
            c->r[15] += 4;
            return;
        }
        if (op == 0 && (bits7_4 == 0xB || bits7_4 == 0xD || bits7_4 == 0xF)) {
            /* extra load/store: halfword, signed byte/halfword, doubleword */
            int pre = (insn >> 24) & 1;
            int up = (insn >> 23) & 1;
            int imm_form = (insn >> 22) & 1;
            int wback = (insn >> 21) & 1;
            int load = (insn >> 20) & 1;
            uint32_t rn = reg_get(c, (insn >> 16) & 0xF);
            uint32_t rd = (insn >> 12) & 0xF;
            uint32_t offset = imm_form ? (((insn >> 4) & 0xF0) | (insn & 0xF))
                                       : reg_get(c, insn & 0xF);
            uint32_t addr = pre ? (up ? rn + offset : rn - offset) : rn;
            int sh = (insn >> 5) & 3;
            if (!pre) { addr = up ? rn + offset : rn - offset; }
            uint32_t value = 0;
            if (load) {
                if (sh == 1) value = read_mem(m, addr, 2);
                else if (sh == 2) value = (uint32_t)(int32_t)(int8_t)read_mem(m, addr, 1);
                else if (sh == 3) value = (uint32_t)(int32_t)(int16_t)read_mem(m, addr, 2);
                else { value = read_mem(m, addr, 4); }
                if (rd != 15) reg_set(c, (int)rd, value);
                else c->r[15] = value & ~1u;
            } else {
                if (sh == 1) write_mem(m, addr, 2, reg_get(c, (int)rd) & 0xFFFF);
                else if (sh == 3) write_mem(m, addr, 2, reg_get(c, (int)rd) & 0xFFFF);
                else write_mem(m, addr, 4, reg_get(c, (int)rd));
            }
            if (wback && rn != 15) reg_set(c, (int)((insn >> 16) & 0xF), up ? rn + offset : rn - offset);
            c->r[15] += 4;
            return;
        }
        if (op == 0 && (insn & 0x0FFFFFF0u) == 0x012FFF10u) { /* BX */
            uint32_t target = reg_get(c, insn & 0xF);
            if (target & 1) c->cpsr |= T_BIT; else c->cpsr &= ~T_BIT;
            c->r[15] = target & ~1u;
            return;
        }
        if (op == 0 && (insn & 0x0FFFFFF0u) == 0x012FFF30u) { /* BLX reg */
            uint32_t target = reg_get(c, insn & 0xF);
            reg_set(c, 14, c->r[15] + 4);
            if (target & 1) c->cpsr |= T_BIT; else c->cpsr &= ~T_BIT;
            c->r[15] = target & ~1u;
            return;
        }
        if (op == 0 && (insn & 0x0FFF0FF0u) == 0x016F0F10u) { /* CLZ */
            uint32_t value = reg_get(c, insn & 0xF);
            int count = 0;
            while (count < 32 && !(value & (0x80000000u >> count))) count++;
            reg_set(c, (int)((insn >> 12) & 0xF), (uint32_t)count);
            c->r[15] += 4;
            return;
        }
        if (op == 0 && (insn & 0x0F800000u) == 0x01000000u &&
            ((insn >> 21) & 3) == 0 && ((insn >> 12) & 0xF) == 0xF) { /* MRS */
            int spsr = (insn >> 22) & 1;
            uint32_t value = spsr ? c->spsr[mode_index(c->cpsr)] : c->cpsr;
            reg_set(c, (int)((insn >> 12) & 0xF), value);
            c->r[15] += 4;
            return;
        }
        if (op == 0 && (insn & 0x0F800000u) == 0x01000000u &&
            ((insn >> 21) & 3) == 2 && ((insn >> 12) & 0xF) == 0xF) { /* MSR register */
            uint32_t value = reg_get(c, insn & 0xF);
            int spsr = (insn >> 22) & 1;
            uint32_t mask = 0;
            if (insn & (1u << 16)) mask |= 0xFF000000u;
            if (insn & (1u << 17)) mask |= 0x00FF0000u;
            if (insn & (1u << 18)) mask |= 0x0000FF00u;
            if (insn & (1u << 19)) mask |= 0x000000FFu;
            if (spsr) {
                int mi = mode_index(c->cpsr);
                c->spsr[mi] = (c->spsr[mi] & ~mask) | (value & mask);
            } else {
                c->cpsr = (c->cpsr & ~mask) | (value & mask);
            }
            c->r[15] += 4;
            return;
        }
        if ((insn & 0x0FF00000u) == 0x03000000u) { /* MOVW */
            uint32_t imm16 = ((insn >> 4) & 0xF000u) | (insn & 0xFFFu);
            reg_set(c, (insn >> 12) & 0xF, imm16);
            c->r[15] += 4;
            return;
        }
        if ((insn & 0x0FF00000u) == 0x03400000u) { /* MOVT */
            uint32_t imm16 = ((insn >> 4) & 0xF000u) | (insn & 0xFFFu);
            uint32_t rd = (insn >> 12) & 0xF;
            reg_set(c, rd, (reg_get(c, rd) & 0xFFFFu) | (imm16 << 16));
            c->r[15] += 4;
            return;
        }
        if (op == 1 && (insn & 0x0F800000u) == 0x03000000u &&
            ((insn >> 21) & 3) == 2 && ((insn >> 12) & 0xF) == 0xF) { /* MSR immediate */
            uint32_t value = operand2(m, insn, NULL);
            uint32_t mask = 0;
            if (insn & (1u << 16)) mask |= 0xFF000000u;
            if (insn & (1u << 17)) mask |= 0x00FF0000u;
            if (insn & (1u << 18)) mask |= 0x0000FF00u;
            if (insn & (1u << 19)) mask |= 0x000000FFu;
            int spsr = (insn >> 22) & 1;
            if (spsr) {
                int mi = mode_index(c->cpsr);
                c->spsr[mi] = (c->spsr[mi] & ~mask) | (value & mask);
            } else {
                c->cpsr = (c->cpsr & ~mask) | (value & mask);
            }
            c->r[15] += 4;
            return;
        }
        /* data processing */
        int carry = (c->cpsr & C_BIT) ? 1 : 0;
        uint32_t opcode = (insn >> 21) & 0xF;
        int s = (insn >> 20) & 1;
        uint32_t rn = reg_get(c, (insn >> 16) & 0xF);
        uint32_t rd = (insn >> 12) & 0xF;
        uint32_t value = operand2(m, insn, &carry);
        uint32_t result = 0;
        int set = s;
        switch (opcode) {
        case 0: result = rn & value; break;
        case 1: result = rn ^ value; break;
        case 2: result = sub_carry(c, rn, value, 1, s); set = 0; break;
        case 3: result = sub_carry(c, value, rn, 1, s); set = 0; break;
        case 4: result = add_carry(c, rn, value, 0, s); set = 0; break;
        case 5: result = add_carry(c, rn, value, (uint32_t)carry, s); set = 0; break;
        case 6: result = sub_carry(c, rn, value, (uint32_t)carry, s); set = 0; break;
        case 7: result = sub_carry(c, value, rn, (uint32_t)carry, s); set = 0; break;
        case 8: result = rn & value; set = 1; break; /* TST */
        case 9: result = rn ^ value; set = 1; break; /* TEQ */
        case 10: sub_carry(c, rn, value, 1, 1); result = 0; set = 0; break; /* CMP */
        case 11: add_carry(c, rn, value, 0, 1); result = 0; set = 0; break; /* CMN */
        case 12: result = rn | value; break;
        case 13: result = value; break;
        case 14: result = rn & ~value; break;
        default: result = ~value; break;
        }
        if (set) {
            c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT)) |
                      (result & N_BIT) | (result == 0 ? Z_BIT : 0) | ((uint32_t)carry ? C_BIT : 0);
        }
        if (opcode >= 8 && opcode <= 11) { /* TST/TEQ/CMP/CMN write no register */
            c->r[15] += 4;
            return;
        }
        if (rd == 15) {
            if (s) {
                int mi = mode_index(c->cpsr);
                c->cpsr = (c->spsr[mi] & ~T_BIT) | (c->spsr[mi] & T_BIT);
                c->r[15] = result & ~1u;
            } else {
                c->r[15] = result & ~1u;
            }
        } else {
            reg_set(c, (int)rd, result);
            c->r[15] += 4;
        }
        return;
    }

    if (op == 2 || op == 3) { /* load/store */
        int imm_form = !(insn & (1u << 25));
        int pre = (insn >> 24) & 1;
        int up = (insn >> 23) & 1;
        int byte = (insn >> 22) & 1;
        int wback = (insn >> 21) & 1;
        int load = (insn >> 20) & 1;
        uint32_t rn = reg_get(c, (insn >> 16) & 0xF);
        uint32_t rd = (insn >> 12) & 0xF;
        uint32_t offset = imm_form ? (insn & 0xFFF)
                                   : shift_value(reg_get(c, insn & 0xF), (insn >> 5) & 3,
                                                 (insn >> 7) & 0x1F, NULL);
        uint32_t addr = up ? rn + offset : rn - offset;
        if (!pre) addr = up ? rn + offset : rn - offset;
        if (load) {
            uint32_t value;
            if (byte) {
                value = read_mem(m, addr, 1);
            } else {
                value = read_mem(m, addr, 4);
                if (addr & 3) {
                    /* unaligned LDR: rotate */
                    uint32_t aligned = read_mem(m, addr & ~3u, 4);
                    value = (aligned >> ((addr & 3) * 8)) | (aligned << (32 - (addr & 3) * 8));
                }
            }
            if (rd == 15) {
                if (value & 1) c->cpsr |= T_BIT; else c->cpsr &= ~T_BIT;
                c->r[15] = value & ~1u;
                return;
            }
            reg_set(c, (int)rd, value);
        } else {
            write_mem(m, addr, byte ? 1 : 4, reg_get(c, (int)rd));
        }
        if (wback && rn != 15) reg_set(c, (int)((insn >> 16) & 0xF), up ? rn + offset : rn - offset);
        c->r[15] += 4;
        return;
    }

    if (op == 4) { /* block transfer */
        int pre = (insn >> 24) & 1;
        int up = (insn >> 23) & 1;
        int s = (insn >> 22) & 1;
        int wback = (insn >> 21) & 1;
        int load = (insn >> 20) & 1;
        uint32_t rn = reg_get(c, (insn >> 16) & 0xF);
        uint32_t list = insn & 0xFFFF;
        int count = 0;
        for (int i = 0; i < 16; i++) if (list & (1u << i)) count++;
        uint32_t address = up ? rn : rn - (uint32_t)count * 4;
        if (pre) address = up ? rn + 4 : rn - (uint32_t)count * 4;
        uint32_t new_rn = up ? rn + (uint32_t)count * 4 : rn - (uint32_t)count * 4;
        for (int i = 0; i < 16; i++) {
            if (!(list & (1u << i))) continue;
            if (load) {
                uint32_t value = read_mem(m, address, 4);
                if (i == 15) {
                    if (value & 1) c->cpsr |= T_BIT; else c->cpsr &= ~T_BIT;
                    c->r[15] = value & ~1u;
                } else {
                    reg_set(c, i, value);
                }
            } else {
                write_mem(m, address, 4, reg_get(c, i));
            }
            address += 4;
        }
        if (wback) reg_set(c, (int)((insn >> 16) & 0xF), new_rn);
        if (!(load && (list & 0x8000))) c->r[15] += 4;
        (void)s;
        return;
    }

    if (op == 5) { /* B / BL */
        int32_t offset = (int32_t)(insn & 0xFFFFFF);
        if (offset & 0x800000) offset |= 0xFF000000;
        uint32_t target = c->r[15] + 8 + (uint32_t)(offset << 2);
        if (insn & (1u << 24)) reg_set(c, 14, c->r[15] + 4);
        c->r[15] = target;
        return;
    }

    if (op == 7) { /* SVC / coprocessor */
        if (insn & (1u << 24)) {
            c->r[15] += 4;
            raise_exception(m, 0x08, AEMU_MODE_SVC);
            return;
        }
        int cp = (insn >> 8) & 0xF;
        int load = (insn >> 20) & 1;
        if (cp == 15) {
            uint32_t crn = (insn >> 16) & 0xF;
            uint32_t crm = insn & 0xF;
            uint32_t rd = (insn >> 12) & 0xF;
            uint32_t value = 0;
            if (load) {
                switch (crn) {
                case 0: value = 0x410FB767u; break; /* MIDR: Cortex-A8 */
                case 1: value = c->sctlr; break;
                case 2: value = (insn & 0x20) ? c->ttbr1 : c->ttbr0; break;
                case 3: value = c->dacr; break;
                case 5: value = 0; break;
                case 6: value = 0; break;
                case 13: value = (insn & 0x20) ? c->fcse : 0; break;
                case 14:
                    if (crm == 0) value = (uint32_t)(c->instructions / 24);
                    else if (crm == 1) value = c->cntfrq;
                    else if (crm == 2) value = c->sctlr;
                    else value = 0;
                    break;
                case 15: value = 0x410FC080u; break;
                default: value = 0; break;
                }
                reg_set(c, (int)rd, value);
            } else {
                uint32_t value2 = reg_get(c, (int)rd);
                switch (crn) {
                case 1: c->sctlr = value2; break;
                case 2: if (insn & 0x20) c->ttbr1 = value2; else c->ttbr0 = value2; break;
                case 3: c->dacr = value2; break;
                case 7: break; /* cache maintenance: no-op for the interpreter */
                case 8: break; /* TLB maintenance */
                case 13: if (insn & 0x20) c->fcse = value2; break;
                default: break;
                }
                memset(c->tlb, 0, sizeof(c->tlb));
            }
            c->r[15] += 4;
            return;
        }
        c->r[15] += 4;
        return;
    }

    c->r[15] += 4;
}

/* ---- Thumb ---- */

static void thumb_execute(AemuMachine *m, uint16_t insn) {
    AemuCpu *c = &m->cpu;
    uint32_t pc = c->r[15];

    if (insn >= 0xE800) {
        /* 32-bit Thumb-2: read the second half */
        uint16_t second = (uint16_t)read_mem(m, pc + 2, 2);
        (void)second;
        uint32_t op1 = (insn >> 11) & 0x3;
        uint32_t op2 = (insn >> 4) & 0x7F;
        if (op1 == 2 && (op2 & 0x64) == 0x04) { /* load/store word/byte, imm12 */
            int load = (insn >> 4) & 1;
            uint32_t rn = insn & 0xF;
            uint32_t rt = (second >> 12) & 0xF;
            uint32_t imm12 = second & 0xFFF;
            uint32_t addr = reg_get(c, (int)rn) + imm12;
            if (load) reg_set(c, (int)rt, read_mem(m, addr, 4));
            else write_mem(m, addr, 4, reg_get(c, (int)rt));
            c->r[15] += 4;
            return;
        }
        if (op1 == 2 && (op2 & 0x7C) == 0x00) { /* ADD.W/SUB.W immediate */
            int sub = (insn >> 4) & 1;
            uint32_t rn = insn & 0xF;
            uint32_t rd = (second >> 8) & 0xF;
            uint32_t imm = (second & 0xFF) | ((second & 0x0400) ? 0 : 0);
            uint32_t base = reg_get(c, (int)rn);
            reg_set(c, (int)rd, sub ? base - imm : base + imm);
            c->r[15] += 4;
            return;
        }
        if (op1 == 3 && (insn & 0xF800) == 0xF000 && (second & 0xD000) == 0xD000) { /* BL */
            int32_t s = (insn >> 10) & 1;
            int32_t j1 = (second >> 13) & 1;
            int32_t j2 = (second >> 11) & 1;
            int32_t i1 = !(j1 ^ s);
            int32_t i2 = !(j2 ^ s);
            int32_t imm = (s << 24) | (i1 << 23) | (i2 << 22) | ((insn & 0x3FF) << 12) | ((second & 0x7FF) << 1);
            if (imm & 0x01000000) imm |= 0xFE000000;
            reg_set(c, 14, (pc + 4) | 1);
            c->r[15] = pc + 4 + (uint32_t)imm;
            return;
        }
        if ((insn & 0xFFF0) == 0xF380 && (second & 0x8000)) { /* MSR/MRS Thumb-2 - no-op */
            c->r[15] += 4;
            return;
        }
        m->faulted = 1;
        snprintf(m->fault_reason, sizeof(m->fault_reason), "unsupported Thumb-2 instruction 0x%04X 0x%04X", insn, second);
        return;
    }

    if (insn < 0x2000) { /* shift/add/subtract register or immediate */
        uint32_t rd = insn & 7;
        uint32_t rs = (insn >> 3) & 7;
        uint32_t value = reg_get(c, (int)rs);
        if (insn < 0x1800) {
            int type = (insn >> 11) & 3;
            uint32_t amount = (insn >> 6) & 0x1F;
            int carry = (c->cpsr & C_BIT) ? 1 : 0;
            uint32_t result = shift_value(value, type, amount, &carry);
            reg_set(c, (int)rd, result);
            c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT)) |
                      (result & N_BIT) | (result == 0 ? Z_BIT : 0) | (carry ? C_BIT : 0);
        } else if (insn < 0x1C00) {
            uint32_t imm = (insn >> 6) & 7;
            reg_set(c, (int)rd, (insn & 0x0200) ? value - imm : value + imm);
            set_nz(c, reg_get(c, (int)rd));
        } else {
            uint32_t rn = (insn >> 6) & 7;
            reg_set(c, (int)rd, (insn & 0x0200) ? value - reg_get(c, (int)rn) : value + reg_get(c, (int)rn));
            set_nz(c, reg_get(c, (int)rd));
        }
        c->r[15] += 2;
        return;
    }
    if (insn < 0x4000) { /* mov/cmp/add/sub imm8 */
        uint32_t rd = (insn >> 8) & 7;
        uint32_t imm = insn & 0xFF;
        switch ((insn >> 11) & 3) {
        case 0: reg_set(c, (int)rd, imm); set_nz(c, imm); break;
        case 1: reg_set(c, (int)rd, sub_carry(c, reg_get(c, (int)rd), imm, 1, 1)); break;
        case 2: reg_set(c, (int)rd, add_carry(c, reg_get(c, (int)rd), imm, 0, 1)); break;
        default: reg_set(c, (int)rd, sub_carry(c, reg_get(c, (int)rd), imm, 1, 1)); break;
        }
        c->r[15] += 2;
        return;
    }
    if (insn < 0x4400) { /* ALU operations */
        uint32_t op = (insn >> 6) & 0xF;
        uint32_t rd = insn & 7;
        uint32_t rs = (insn >> 3) & 7;
        uint32_t a = reg_get(c, (int)rd);
        uint32_t b = reg_get(c, (int)rs);
        int carry = (c->cpsr & C_BIT) ? 1 : 0;
        uint32_t result = 0;
        switch (op) {
        case 0x0: result = a & b; set_nz(c, result); break;
        case 0x1: result = a ^ b; set_nz(c, result); break;
        case 0x2: { result = shift_value(a, 0, b & 0xFF, &carry);
            c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT)) | (result & N_BIT) | (result == 0 ? Z_BIT : 0) | (carry ? C_BIT : 0); break; }
        case 0x3: { result = shift_value(a, 1, b & 0xFF, &carry);
            c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT)) | (result & N_BIT) | (result == 0 ? Z_BIT : 0) | (carry ? C_BIT : 0); break; }
        case 0x4: { result = shift_value(a, 2, b & 0xFF, &carry);
            c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT)) | (result & N_BIT) | (result == 0 ? Z_BIT : 0) | (carry ? C_BIT : 0); break; }
        case 0x5: result = add_carry(c, a, b, (uint32_t)carry, 1); break;
        case 0x6: result = sub_carry(c, a, b, (uint32_t)carry, 1); break;
        case 0x7: { result = shift_value(a, 3, b & 0xFF, &carry);
            c->cpsr = (c->cpsr & ~(N_BIT | Z_BIT | C_BIT)) | (result & N_BIT) | (result == 0 ? Z_BIT : 0) | (carry ? C_BIT : 0); break; }
        case 0x8: set_nz(c, a & b); result = a; break;
        case 0x9: sub_carry(c, 0, b, 1, 1); result = 0; break;
        case 0xA: sub_carry(c, a, b, 1, 1); result = 0; break;
        case 0xB: add_carry(c, a, b, 0, 1); result = 0; break;
        case 0xC: result = a | b; set_nz(c, result); break;
        case 0xD: result = a * b; set_nz(c, result); break;
        case 0xE: result = a & ~b; set_nz(c, result); break;
        default: result = ~b; set_nz(c, result); break;
        }
        if (op != 0x8 && op != 0xA && op != 0xB && op != 0x9) reg_set(c, (int)rd, result);
        c->r[15] += 2;
        return;
    }
    if (insn < 0x4800) { /* hi register ops / BX */
        uint32_t op = (insn >> 8) & 3;
        uint32_t rd = (insn & 7) | ((insn >> 4) & 8);
        uint32_t rs = (insn >> 3) & 0xF;
        uint32_t a = reg_get(c, (int)rd);
        uint32_t b = reg_get(c, (int)rs);
        switch (op) {
        case 0: if (rd != 15) { reg_set(c, (int)rd, a + b); set_nz(c, a + b); } break;
        case 1: sub_carry(c, a, b, 1, 1); break;
        case 2: if (rd != 15) { reg_set(c, (int)rd, b); set_nz(c, b); } break;
        default:
            if (insn & 0x80) reg_set(c, 14, (c->r[15] + 2) | 1);
            if (b & 1) c->cpsr |= T_BIT; else c->cpsr &= ~T_BIT;
            c->r[15] = b & ~1u;
            return;
        }
        c->r[15] += 2;
        return;
    }
    if (insn < 0x5000) { /* LDR Rd, [PC, #imm] */
        uint32_t rd = (insn >> 8) & 7;
        uint32_t addr = ((c->r[15] + 4) & ~3u) + (uint32_t)((insn & 0xFF) * 4);
        reg_set(c, (int)rd, read_mem(m, addr, 4));
        c->r[15] += 2;
        return;
    }
    if (insn < 0x6000) { /* load/store register offset */
        uint32_t op = (insn >> 9) & 7;
        uint32_t rm = (insn >> 6) & 7;
        uint32_t rn = (insn >> 3) & 7;
        uint32_t rd = insn & 7;
        uint32_t addr = reg_get(c, (int)rn) + reg_get(c, (int)rm);
        switch (op) {
        case 0: write_mem(m, addr, 4, reg_get(c, (int)rd)); break;
        case 1: write_mem(m, addr, 2, reg_get(c, (int)rd)); break;
        case 2: write_mem(m, addr, 1, reg_get(c, (int)rd)); break;
        case 3: reg_set(c, (int)rd, (uint32_t)(int32_t)(int8_t)read_mem(m, addr, 1)); break;
        case 4: reg_set(c, (int)rd, read_mem(m, addr, 4)); break;
        case 5: reg_set(c, (int)rd, read_mem(m, addr, 2)); break;
        case 6: reg_set(c, (int)rd, read_mem(m, addr, 1)); break;
        default: reg_set(c, (int)rd, (uint32_t)(int32_t)(int16_t)read_mem(m, addr, 2)); break;
        }
        c->r[15] += 2;
        return;
    }
    if (insn < 0x9000) { /* load/store immediate offset */
        uint32_t op = (insn >> 11) & 3;
        uint32_t imm = (insn >> 6) & 0x1F;
        uint32_t rn = (insn >> 3) & 7;
        uint32_t rd = insn & 7;
        uint32_t addr;
        if (op == 1) {
            addr = reg_get(c, (int)rn) + imm * 4;
            reg_set(c, (int)rd, read_mem(m, addr, 4));
        } else if (op == 2) {
            addr = reg_get(c, (int)rn) + imm;
            reg_set(c, (int)rd, read_mem(m, addr, 1));
        } else {
            addr = reg_get(c, (int)rn) + imm * 4;
            write_mem(m, addr, 4, reg_get(c, (int)rd));
        }
        c->r[15] += 2;
        return;
    }
    if (insn < 0xA000) { /* SP-relative load/store */
        uint32_t rd = (insn >> 8) & 7;
        uint32_t addr = reg_get(c, 13) + (uint32_t)((insn & 0xFF) * 4);
        if (insn & 0x0800) reg_set(c, (int)rd, read_mem(m, addr, 4));
        else write_mem(m, addr, 4, reg_get(c, (int)rd));
        c->r[15] += 2;
        return;
    }
    if (insn < 0xB000) { /* ADR / ADD Rd, SP, #imm */
        uint32_t rd = (insn >> 8) & 7;
        uint32_t imm = (uint32_t)((insn & 0xFF) * 4);
        uint32_t base = (insn & 0x0800) ? reg_get(c, 13) : ((c->r[15] + 4) & ~3u);
        reg_set(c, (int)rd, base + imm);
        c->r[15] += 2;
        return;
    }
    if (insn < 0xC000) { /* ADD/SUB SP, #imm */
        uint32_t imm = (uint32_t)((insn & 0x7F) * 4);
        reg_set(c, 13, (insn & 0x80) ? reg_get(c, 13) - imm : reg_get(c, 13) + imm);
        c->r[15] += 2;
        return;
    }
    if (insn < 0xD000) { /* LDMIA/STMIA */
        uint32_t rn = (insn >> 8) & 7;
        uint32_t list = insn & 0xFF;
        uint32_t addr = reg_get(c, (int)rn);
        for (int i = 0; i < 8; i++) {
            if (!(list & (1u << i))) continue;
            if (insn & 0x0800) reg_set(c, i, read_mem(m, addr, 4));
            else write_mem(m, addr, 4, reg_get(c, i));
            addr += 4;
        }
        if (!(insn & 0x0800) || !(list & (1u << ((insn >> 8) & 7)))) {
            reg_set(c, (int)rn, addr);
        }
        c->r[15] += 2;
        return;
    }
    if (insn < 0xE000) {
        if (insn == 0xDF00) { c->r[15] += 2; raise_exception(m, 0x08, AEMU_MODE_SVC); return; }
        if (insn >= 0xDE00) { c->r[15] += 2; return; }
        int cond = (insn >> 8) & 0xF;
        if (condition_passed(c, cond)) {
            int32_t offset = (int32_t)(int8_t)(insn & 0xFF) * 2;
            c->r[15] = c->r[15] + 4 + (uint32_t)offset;
        } else {
            c->r[15] += 2;
        }
        return;
    }
    if (insn < 0xF000) { /* B */
        int32_t offset = (int32_t)(insn & 0x7FF);
        if (offset & 0x400) offset |= 0xFFFFF800;
        c->r[15] = c->r[15] + 4 + (uint32_t)(offset << 1);
        return;
    }
    /* 0xF000-0xF7FF: BL prefix (handled by the 0xE800+ branch above for BLX) */
    if (insn < 0xF800) {
        uint16_t second = (uint16_t)read_mem(m, pc + 2, 2);
        int32_t hi = (int32_t)(insn & 0x7FF);
        if (hi & 0x400) hi |= 0xFFFFF800;
        uint32_t target = pc + 4 + (uint32_t)(hi << 12) + (uint32_t)((second & 0x7FF) << 1);
        reg_set(c, 14, (pc + 2) | 1);
        c->r[15] = target;
        return;
    }
    /* BLX suffix */
    {
        uint16_t second = (uint16_t)read_mem(m, pc + 2, 2);
        (void)second;
        reg_set(c, 14, (pc + 2) | 1);
        c->r[15] = pc + 4;
        return;
    }
}

uint64_t aemu_cpu_run(AemuMachine *m, uint64_t budget) {
    AemuCpu *c = &m->cpu;
    uint64_t executed = 0;
    static long trace_from = -1, trace_to = -1;
    if (trace_from < 0) {
        const char *t = getenv("AEMU_TRACE");
        trace_from = 0; trace_to = 0;
        if (t && *t) { trace_from = strtol(t, NULL, 0); trace_to = trace_from + 400; }
    }
    while (executed < budget && !m->faulted) {
        if (c->instructions >= (uint64_t)trace_from && c->instructions < (uint64_t)trace_to) {
            uint32_t tpa = 0;
            uint32_t tinsn = aemu_mmu_translate(m, c->r[15], 0, &tpa) ? aemu_bus_read(m, tpa, 4, NULL) : 0;
            fprintf(stderr, "[trace] pc=%08X insn=%08X r0=%08X r1=%08X r2=%08X r3=%08X r7=%08X r11=%08X cpsr=%08X\n",
                    c->r[15], tinsn, c->r[0], c->r[1], c->r[2], c->r[3], c->r[7], c->r[11], c->cpsr);
        }
        if ((c->cpsr & T_BIT)) {
            uint32_t pc = c->r[15];
            if (pc & 1) { c->r[15] = pc & ~1u; }
            uint32_t pa;
            if (!aemu_mmu_translate(m, c->r[15], 0, &pa)) {
                m->faulted = 1;
                snprintf(m->fault_reason, sizeof(m->fault_reason), "prefetch abort at 0x%08X", c->r[15]);
                break;
            }
            uint32_t insn = aemu_bus_read(m, pa, 2, NULL);
            thumb_execute(m, (uint16_t)insn);
        } else {
            uint32_t pa;
            if (!aemu_mmu_translate(m, c->r[15], 0, &pa)) {
                m->faulted = 1;
                snprintf(m->fault_reason, sizeof(m->fault_reason), "prefetch abort at 0x%08X", c->r[15]);
                break;
            }
            uint32_t insn = aemu_bus_read(m, pa, 4, NULL);
            arm_execute(m, insn);
        }
        executed++;
        c->instructions++;
        if (m->irq_pending && !(c->cpsr & 0x80)) {
            m->irq_pending = 0;
            raise_exception(m, 0x18, AEMU_MODE_IRQ);
        }
    }
    return executed;
}
