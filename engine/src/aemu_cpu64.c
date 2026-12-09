/* AArch64 interpreter: the 64-bit half of the engine.
 *
 * The interpreter is the default execution mode: it needs no writable-execute memory, so a ROM
 * boots with JIT off and no debugger attached. It covers the integer subset an Android kernel and
 * its early userspace use (data processing, loads/stores, branches, system registers, a 4 KB
 * granule MMU walk), and it shares the machine's devices with the ARMv7 core.
 */
#include "aemu_internal.h"
#include <string.h>
#include <stdio.h>

static uint64_t ones(uint32_t n) { return n >= 64 ? ~0ull : ((1ull << n) - 1); }

static uint64_t decode_bitmask(uint32_t n, uint32_t imms, uint32_t immr, int sf) {
    int len = 31 - __builtin_clz((n << 6) | (~imms & 0x3F));
    if (len < 1) len = 1;
    int levels = (1 << len) - 1;
    int s = (int)(imms & levels);
    int r = (int)(immr & levels);
    int esize = 1 << len;
    uint64_t welem = ones(s + 1);
    uint64_t wmask = r == 0 ? welem : ((welem >> r) | (welem << (esize - r)));
    wmask &= ones(esize);
    uint64_t out = 0;
    for (int i = 0; i < 64; i += esize) out |= wmask << i;
    return sf ? out : (out & 0xFFFFFFFFull);
}

static uint64_t shift_reg(uint64_t value, int type, int amount, int sf) {
    if (amount == 0) return value;
    switch (type) {
    case 0: return value << amount;
    case 1: return sf ? (value >> amount) : ((uint32_t)value >> amount);
    case 2: return sf ? (uint64_t)((int64_t)value >> amount) : (uint64_t)((int32_t)value >> amount);
    default: {
        int bits = sf ? 64 : 32;
        uint64_t v = sf ? value : (uint32_t)value;
        return (v >> amount) | (v << (bits - amount));
    }
    }
}

static int cond_holds(uint32_t cond, uint32_t nzcv) {
    int n = (nzcv >> 31) & 1, z = (nzcv >> 30) & 1, c = (nzcv >> 29) & 1, v = (nzcv >> 28) & 1;
    switch (cond >> 1) {
    case 0: return z;
    case 1: return c;
    case 2: return n;
    case 3: return v;
    case 4: return c && !z;
    case 5: return n == v;
    case 6: return n == v && !z;
    case 7: return 1;
    }
    return 0;
}

static void set_nz(uint64_t result, int sf, uint32_t *nzcv) {
    uint64_t sign = sf ? (1ull << 63) : (1ull << 31);
    uint64_t mask = sf ? ~0ull : 0xFFFFFFFFull;
    if (result & sign) *nzcv |= 0x80000000u; else *nzcv &= ~0x80000000u;
    if ((result & mask) == 0) *nzcv |= 0x40000000u; else *nzcv &= ~0x40000000u;
}

/* Register 31 is XZR in data processing and SP in the addressing contexts below. */
static uint64_t read_reg(AemuMachine *m, int index, int sf) {
    if (index == 31) return 0;
    uint64_t v = m->cpu64.x[index];
    return sf ? v : (uint32_t)v;
}

static void write_reg(AemuMachine *m, int index, int sf, uint64_t value) {
    if (index == 31) return;
    m->cpu64.x[index] = sf ? value : (uint32_t)value;
}

static void write_sp_reg(AemuMachine *m, int index, int sf, uint64_t value) {
    if (index == 31) { m->cpu64.sp = value; return; }
    m->cpu64.x[index] = sf ? value : (uint32_t)value;
}

static uint64_t reg_or_sp(AemuMachine *m, int index) {
    return index == 31 ? m->cpu64.sp : m->cpu64.x[index];
}

/* ---- memory ------------------------------------------------------------- */

static int translate64(AemuMachine *m, uint64_t va, int write, uint64_t *pa) {
    AemuCpu64 *c = &m->cpu64;
    (void)write;
    if (!(c->sctlr & 1)) { *pa = va; return 0; }
    uint64_t tcr = c->tcr;
    int t0sz = (int)(tcr & 0x3F);
    int t1sz = (int)((tcr >> 16) & 0x3F);
    int high = (va >> 55) != 0;
    int tsz = high ? t1sz : t0sz;
    uint64_t ttbr = high ? c->ttbr1 : c->ttbr0;
    int va_bits = 64 - tsz;
    int level = va_bits >= 48 ? 0 : (va_bits >= 39 ? 1 : (va_bits >= 36 ? 2 : 3));
    uint64_t table = ttbr & 0x0000FFFFFFFFF000ull;
    for (; level <= 3; level++) {
        int shift = 12 + (3 - level) * 9;
        uint64_t index = (va >> shift) & 0x1FF;
        uint64_t address = table + index * 8;
        int fault = 0;
        uint64_t desc = aemu_bus_read64(m, address, 8, &fault);
        if (fault) return -1;
        int type = (int)(desc & 3);
        if (type == 0) return -1;
        if (type == 1 && level >= 1) {
            uint64_t base = desc & 0x0000FFFFFFE00000ull;
            *pa = base + (va & ((1ull << shift) - 1));
            return 0;
        }
        if (type == 3) {
            if (level == 3) {
                uint64_t base = desc & 0x0000FFFFFFF000ull;
                *pa = base + (va & 0xFFF);
                return 0;
            }
            table = desc & 0x0000FFFFFFFFF000ull;
            continue;
        }
        return -1;
    }
    return -1;
}

uint64_t aemu_bus_read64(AemuMachine *m, uint64_t pa, int size, int *fault) {
    if (fault) *fault = 0;
    if (pa < 0x100000000ull) return aemu_bus_read(m, (uint32_t)pa, size, fault);
    if (fault) *fault = 1;
    return 0;
}

void aemu_bus_write64(AemuMachine *m, uint64_t pa, int size, uint64_t value, int *fault) {
    if (fault) *fault = 0;
    if (pa < 0x100000000ull) {
        if (size == 8) {
            aemu_bus_write(m, (uint32_t)pa, 4, (uint32_t)value, fault);
            if (fault && *fault) return;
            aemu_bus_write(m, (uint32_t)pa + 4, 4, (uint32_t)(value >> 32), fault);
        } else {
            aemu_bus_write(m, (uint32_t)pa, size, (uint32_t)value, fault);
        }
        return;
    }
    if (fault) *fault = 1;
}

static uint64_t mem_read(AemuMachine *m, uint64_t va, int size) {
    uint64_t pa = 0;
    if (translate64(m, va, 0, &pa) != 0) {
        m->faulted = 1;
        m->cpu64.far = va;
        snprintf(m->fault_reason, sizeof(m->fault_reason), "data abort reading 0x%llX", (unsigned long long)va);
        return 0;
    }
    int fault = 0;
    uint64_t value = aemu_bus_read64(m, pa, size, &fault);
    if (fault) {
        m->faulted = 1;
        snprintf(m->fault_reason, sizeof(m->fault_reason),
                 "unmapped read 0x%llX (pc 0x%llX sp 0x%llX)", (unsigned long long)pa,
                 (unsigned long long)m->cpu64.pc, (unsigned long long)m->cpu64.sp);
        return 0;
    }
    return value;
}

static void mem_write(AemuMachine *m, uint64_t va, int size, uint64_t value) {
    uint64_t pa = 0;
    if (translate64(m, va, 1, &pa) != 0) {
        m->faulted = 1;
        m->cpu64.far = va;
        snprintf(m->fault_reason, sizeof(m->fault_reason), "data abort writing 0x%llX", (unsigned long long)va);
        return;
    }
    int fault = 0;
    aemu_bus_write64(m, pa, size, value, &fault);
    if (fault) {
        m->faulted = 1;
        snprintf(m->fault_reason, sizeof(m->fault_reason),
                 "unmapped write 0x%llX (pc 0x%llX sp 0x%llX)", (unsigned long long)pa,
                 (unsigned long long)m->cpu64.pc, (unsigned long long)m->cpu64.sp);
    }
}

static uint32_t fetch(AemuMachine *m, uint64_t pc) {
    uint64_t pa = 0;
    if (translate64(m, pc, 0, &pa) != 0) return 0;
    int fault = 0;
    uint32_t value = (uint32_t)aemu_bus_read64(m, pa, 4, &fault);
    return fault ? 0 : value;
}

/* ---- system registers --------------------------------------------------- */

static uint64_t sysreg_read(AemuMachine *m, int op0, int op1, int crn, int crm, int op2) {
    AemuCpu64 *c = &m->cpu64;
    if (op0 == 3 && op1 == 3 && crn == 14 && crm == 0 && op2 == 0) return c->cntfrq ? c->cntfrq : 24000000;
    if (op0 == 3 && op1 == 3 && crn == 14 && crm == 0 && op2 == 1) return aemu_now_ms() * 24000ull;
    if (op0 == 3 && op1 == 0 && crn == 4 && crm == 2 && op2 == 2) return (uint64_t)c->current_el << 2;
    if (op0 == 3 && op1 == 3 && crn == 4 && crm == 2 && op2 == 1) return c->daif;
    if (op0 == 3 && op1 == 0 && crn == 4 && crm == 2 && op2 == 0) return (uint64_t)c->spsel;
    if (op0 == 3 && op1 == 3 && crn == 13 && crm == 0 && op2 == 2) return c->tpidr_el0;
    if (op0 == 3 && op1 == 0 && crn == 13 && crm == 0 && op2 == 4) return 0;
    if (op0 == 3 && op1 == 0 && crn == 2 && crm == 0 && op2 == 0) return c->ttbr0;
    if (op0 == 3 && op1 == 0 && crn == 2 && crm == 0 && op2 == 1) return c->ttbr1;
    if (op0 == 3 && op1 == 0 && crn == 2 && crm == 0 && op2 == 2) return c->tcr;
    if (op0 == 3 && op1 == 0 && crn == 1 && crm == 0 && op2 == 0) return c->sctlr;
    if (op0 == 3 && op1 == 0 && crn == 12 && crm == 0 && op2 == 0) return c->vbar;
    if (op0 == 3 && op1 == 0 && crn == 5 && crm == 2 && op2 == 0) return c->esr;
    if (op0 == 3 && op1 == 0 && crn == 6 && crm == 0 && op2 == 0) return c->far;
    if (op0 == 3 && op1 == 0 && crn == 0 && crm == 0 && op2 == 0) return 0x00000000410FD034ull;
    if (op0 == 3 && op1 == 0 && crn == 0 && crm == 0 && op2 == 5) return 0x80000000ull;
    if (op0 == 3 && op1 == 0 && crn == 0 && crm == 4 && op2 == 0) return 0x0000000000000011ull;
    if (op0 == 3 && op1 == 0 && crn == 0 && crm == 7 && op2 == 0) return 0x0000000000112233ull;
    if (op0 == 3 && op1 == 0 && crn == 4 && crm == 1 && op2 == 0) return c->sp;
    return 0;
}

static void sysreg_write(AemuMachine *m, int op0, int op1, int crn, int crm, int op2, uint64_t value) {
    AemuCpu64 *c = &m->cpu64;
    if (op0 == 3 && op1 == 0 && crn == 2 && crm == 0 && op2 == 0) { c->ttbr0 = value; memset(c->tlb, 0, sizeof(c->tlb)); return; }
    if (op0 == 3 && op1 == 0 && crn == 2 && crm == 0 && op2 == 1) { c->ttbr1 = value; memset(c->tlb, 0, sizeof(c->tlb)); return; }
    if (op0 == 3 && op1 == 0 && crn == 2 && crm == 0 && op2 == 2) { c->tcr = value; memset(c->tlb, 0, sizeof(c->tlb)); return; }
    if (op0 == 3 && op1 == 0 && crn == 1 && crm == 0 && op2 == 0) { c->sctlr = value; memset(c->tlb, 0, sizeof(c->tlb)); return; }
    if (op0 == 3 && op1 == 0 && crn == 12 && crm == 0 && op2 == 0) { c->vbar = value; return; }
    if (op0 == 3 && op1 == 3 && crn == 13 && crm == 0 && op2 == 2) { c->tpidr_el0 = value; return; }
    if (op0 == 3 && op1 == 3 && crn == 4 && crm == 2 && op2 == 1) { c->daif = (uint32_t)value & 0x3C0; return; }
    if (op0 == 3 && op1 == 0 && crn == 4 && crm == 2 && op2 == 0) { c->spsel = (uint32_t)(value & 1); return; }
    if (op0 == 3 && op1 == 0 && crn == 5 && crm == 2 && op2 == 0) { c->esr = value; return; }
    if (op0 == 3 && op1 == 0 && crn == 6 && crm == 0 && op2 == 0) { c->far = value; return; }
    if (op0 == 3 && op1 == 0 && crn == 4 && crm == 1 && op2 == 0) { c->sp = value; return; }
    /* cache and TLB maintenance (DC/IC/TLBI) are no-ops for the interpreter */
}

static void ldst(AemuMachine *m, int size, int opc, uint64_t address, int rd) {
    int bytes = 1 << size;
    if (opc == 0) { mem_write(m, address, bytes, read_reg(m, rd, size == 3)); return; }
    uint64_t v = mem_read(m, address, bytes);
    if (opc == 1) { write_reg(m, rd, size == 3, v); return; }
    if (opc == 2) {
        if (size == 2) write_reg(m, rd, 1, (uint64_t)(int64_t)(int32_t)v);
        else if (size == 0) write_reg(m, rd, 1, (uint64_t)(int64_t)(int8_t)v);
        else write_reg(m, rd, 1, (uint64_t)(int64_t)(int16_t)v);
        return;
    }
    if (size == 2) write_reg(m, rd, 0, (uint32_t)(int32_t)v);
    else if (size == 0) write_reg(m, rd, 0, (uint32_t)(int32_t)(int8_t)v);
    else write_reg(m, rd, 0, (uint32_t)(int32_t)(int16_t)v);
}

/* ---- core --------------------------------------------------------------- */

void aemu_cpu64_reset(AemuMachine *m, uint64_t pc) {
    memset(&m->cpu64, 0, sizeof(m->cpu64));
    m->cpu64.pc = pc;
    m->cpu64.sp = AEMU_RAM_BASE + m->ram_size - 0x1000;
    m->cpu64.current_el = 1;
    m->cpu64.spsel = 1;
    m->cpu64.cntfrq = 24000000;
    m->cpu64.daif = 0x3C0;
    m->faulted = 0;
}

uint64_t aemu_cpu64_run(AemuMachine *m, uint64_t max_instructions) {
    AemuCpu64 *c = &m->cpu64;
    uint64_t executed = 0;
    while (executed < max_instructions) {
        if (m->faulted || m->stop_request) break;
        uint32_t insn = fetch(m, c->pc);
        uint64_t next = c->pc + 4;
        int sf, rd, rn, rm;
        executed++;
        c->instructions++;

        if ((insn & 0x7C000000u) == 0x14000000u) { /* B / BL */
            int64_t offset = (int64_t)(insn & 0x03FFFFFFu) << 2;
            if (offset & 0x08000000ll) offset |= ~0x0FFFFFFFll;
            if (insn & 0x80000000u) c->x[30] = next;
            c->pc = c->pc + (uint64_t)offset;
            continue;
        }
        if ((insn & 0xFF000010u) == 0x54000000u) { /* B.cond */
            int64_t offset = (int64_t)((insn >> 5) & 0x7FFFFu) << 2;
            if (offset & 0x100000ll) offset |= ~0x1FFFFFll;
            if (cond_holds(insn & 0xF, c->nzcv)) c->pc = c->pc + (uint64_t)offset;
            else c->pc = next;
            continue;
        }
        if ((insn & 0x7E000000u) == 0x34000000u) { /* CBZ / CBNZ */
            sf = (insn >> 31) & 1;
            int64_t offset = (int64_t)((insn >> 5) & 0x7FFFFu) << 2;
            if (offset & 0x100000ll) offset |= ~0x1FFFFFll;
            int nonzero = (insn >> 24) & 1;
            uint64_t value = read_reg(m, insn & 0x1F, sf);
            if ((value == 0) != (nonzero != 0)) c->pc = c->pc + (uint64_t)offset;
            else c->pc = next;
            continue;
        }
        if ((insn & 0x7E000000u) == 0x36000000u) { /* TBZ / TBNZ */
            int64_t offset = (int64_t)((insn >> 5) & 0x3FFFu) << 2;
            if (offset & 0x8000ll) offset |= ~0x7FFFll;
            int bit = (int)((((insn >> 31) & 1) << 5) | ((insn >> 19) & 0x1F));
            int nonzero = (insn >> 24) & 1;
            uint64_t value = read_reg(m, insn & 0x1F, 1);
            if ((((value >> bit) & 1) != 0) == (nonzero != 0)) c->pc = c->pc + (uint64_t)offset;
            else c->pc = next;
            continue;
        }
        if ((insn & 0xFFFFFC1Fu) == 0xD61F0000u) { c->pc = reg_or_sp(m, (insn >> 5) & 0x1F); continue; }
        if ((insn & 0xFFFFFC1Fu) == 0xD63F0000u) { c->x[30] = next; c->pc = reg_or_sp(m, (insn >> 5) & 0x1F); continue; }
        if ((insn & 0xFFFFFC1Fu) == 0xD65F0000u) { c->pc = reg_or_sp(m, (insn >> 5) & 0x1F); continue; }
        if ((insn & 0xFFFFF01Fu) == 0xD503201Fu) { c->pc = next; continue; }
        if (insn == 0xD4000001u) { /* SVC */
            snprintf(m->fault_reason, sizeof(m->fault_reason), "svc #%u from EL%d at 0x%llX",
                     insn & 0xFFFF, c->current_el, (unsigned long long)c->pc);
            aemu_log_printf(m, "[aemu] %s\n", m->fault_reason);
            c->pc = next;
            continue;
        }
        if ((insn & 0xFFE0001Fu) == 0xD4400002u) { /* HLT */
            aemu_log_printf(m, "[aemu] guest halted at 0x%llX\n", (unsigned long long)c->pc);
            m->booted = 1;
            break;
        }
        if ((insn & 0x1F000000u) == 0x10000000u) { /* ADR / ADRP */
            rd = insn & 0x1F;
            uint64_t immlo = (insn >> 29) & 3;
            uint64_t immhi = (insn >> 5) & 0x7FFFF;
            int64_t imm = (int64_t)((immhi << 2) | immlo);
            if (imm & (1ll << 20)) imm |= ~((1ll << 21) - 1);
            if (insn & 0x80000000u)
                write_reg(m, rd, 1, (c->pc & ~0xFFFull) + ((uint64_t)imm << 12));
            else
                write_reg(m, rd, 1, c->pc + (uint64_t)imm);
            c->pc = next;
            continue;
        }
        if ((insn & 0x1F800000u) == 0x12800000u) { /* move wide */
            sf = (insn >> 31) & 1;
            rd = insn & 0x1F;
            int opc = (insn >> 29) & 3;
            uint32_t hw = (insn >> 21) & 3;
            uint64_t imm = (uint64_t)((insn >> 5) & 0xFFFF) << (hw * 16);
            if (opc == 0) {
                uint64_t v = ~imm;
                write_reg(m, rd, sf, sf ? v : (uint32_t)v);
            } else if (opc == 2) {
                write_reg(m, rd, sf, imm);
            } else if (opc == 3) {
                uint64_t old = read_reg(m, rd, sf);
                uint64_t mask = 0xFFFFull << (hw * 16);
                write_reg(m, rd, sf, (old & ~mask) | imm);
            }
            c->pc = next;
            continue;
        }
        if ((insn & 0x1F000000u) == 0x11000000u) { /* add/sub immediate */
            sf = (insn >> 31) & 1;
            int sub = (insn >> 30) & 1;
            int s = (insn >> 29) & 1;
            uint64_t imm = (insn >> 10) & 0xFFF;
            if ((insn >> 22) & 1) imm <<= 12;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t a = reg_or_sp(m, rn);
            uint64_t result = sub ? a - imm : a + imm;
            if (s) {
                set_nz(result, sf, &c->nzcv);
                int carry = sub ? (a >= imm) : ((result & (sf ? 1ull << 63 : 1ull << 31)) != 0);
                if (carry) c->nzcv |= 0x20000000u; else c->nzcv &= ~0x20000000u;
            }
            write_sp_reg(m, rd, sf, sf ? result : (uint32_t)result);
            c->pc = next;
            continue;
        }
        if ((insn & 0x1F800000u) == 0x12000000u) { /* logical immediate */
            sf = (insn >> 31) & 1;
            int opc = (insn >> 29) & 3;
            int n = (insn >> 22) & 1;
            uint32_t immr = (insn >> 16) & 0x3F;
            uint32_t imms = (insn >> 10) & 0x3F;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t mask = decode_bitmask((uint32_t)n, imms, immr, sf);
            uint64_t a = read_reg(m, rn, sf);
            uint64_t result = opc == 0 ? (a & mask) : (opc == 1 ? (a | mask) : (opc == 2 ? (a ^ mask) : (a & mask)));
            if (opc == 3) set_nz(result, sf, &c->nzcv);
            write_reg(m, rd, sf, result);
            c->pc = next;
            continue;
        }
        if ((insn & 0x1F200000u) == 0x0B000000u) { /* add/sub shifted register */
            sf = (insn >> 31) & 1;
            int sub = (insn >> 30) & 1;
            int s = (insn >> 29) & 1;
            int shift = (insn >> 22) & 3;
            rm = (insn >> 16) & 0x1F;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t b = shift_reg(read_reg(m, rm, sf), shift, (int)((insn >> 10) & 0x3F), sf);
            uint64_t a = read_reg(m, rn, sf);
            uint64_t result = sub ? a - b : a + b;
            if (s) {
                set_nz(result, sf, &c->nzcv);
                int carry = sub ? (a >= b) : ((result & (sf ? 1ull << 63 : 1ull << 31)) != 0);
                if (carry) c->nzcv |= 0x20000000u; else c->nzcv &= ~0x20000000u;
            }
            write_reg(m, rd, sf, result);
            c->pc = next;
            continue;
        }
        if ((insn & 0x1F000000u) == 0x0A000000u) { /* logical shifted register */
            sf = (insn >> 31) & 1;
            int opc = (insn >> 29) & 3;
            int shift = (insn >> 22) & 3;
            int negate = (insn >> 21) & 1;
            rm = (insn >> 16) & 0x1F;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t b = shift_reg(read_reg(m, rm, sf), shift, (int)((insn >> 10) & 0x3F), sf);
            if (negate) b = ~b;
            uint64_t a = read_reg(m, rn, sf);
            uint64_t result = opc == 0 ? (a & b) : (opc == 1 ? (a | b) : (opc == 2 ? (a ^ b) : (a & b)));
            if (opc == 3) set_nz(result, sf, &c->nzcv);
            write_reg(m, rd, sf, result);
            c->pc = next;
            continue;
        }
        if ((insn & 0x1FE00000u) == 0x1A800000u) { /* conditional select */
            sf = (insn >> 31) & 1;
            rm = (insn >> 16) & 0x1F;
            int cond = (insn >> 12) & 0xF;
            int op2 = (insn >> 10) & 3;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t result;
            if (cond_holds(cond, c->nzcv)) result = read_reg(m, rn, sf);
            else {
                uint64_t b = read_reg(m, rm, sf);
                if (op2 == 0) result = b;
                else if (op2 == 1) result = b + 1;
                else if (op2 == 2) result = ~b;
                else result = (uint64_t)(-(int64_t)b);
            }
            write_reg(m, rd, sf, result);
            c->pc = next;
            continue;
        }
        if ((insn & 0x7FE00000u) == 0x1B000000u) { /* multiply add/sub */
            sf = (insn >> 31) & 1;
            rm = (insn >> 16) & 0x1F;
            int sub = (insn >> 15) & 1;
            int ra = (insn >> 10) & 0x1F;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t product = read_reg(m, rn, sf) * read_reg(m, rm, sf);
            uint64_t acc = read_reg(m, ra, sf);
            write_reg(m, rd, sf, sub ? acc - product : acc + product);
            c->pc = next;
            continue;
        }
        if ((insn & 0x7FE00000u) == 0x1AC00000u) { /* two source */
            sf = (insn >> 31) & 1;
            rm = (insn >> 16) & 0x1F;
            int opcode = (insn >> 10) & 0x3F;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t a = read_reg(m, rn, sf);
            uint64_t b = read_reg(m, rm, sf);
            uint64_t result = 0;
            if (opcode == 0x02) result = b ? a / b : 0;
            else if (opcode == 0x03) {
                int64_t sa = sf ? (int64_t)a : (int32_t)a;
                int64_t sb = sf ? (int64_t)b : (int32_t)b;
                result = sb ? (uint64_t)(sa / sb) : 0;
            } else if (opcode == 0x08) result = shift_reg(a, 0, (int)(b & (sf ? 63 : 31)), sf);
            else if (opcode == 0x09) result = shift_reg(a, 1, (int)(b & (sf ? 63 : 31)), sf);
            else if (opcode == 0x0A) result = shift_reg(a, 2, (int)(b & (sf ? 63 : 31)), sf);
            else if (opcode == 0x0B) result = shift_reg(a, 3, (int)(b & (sf ? 63 : 31)), sf);
            write_reg(m, rd, sf, result);
            c->pc = next;
            continue;
        }
        if ((insn & 0x3A000000u) == 0x28000000u) { /* load/store pair */
            int opc = (insn >> 30) & 1;
            int load = (insn >> 22) & 1;
            int mode = (insn >> 23) & 3;
            int64_t offset = (int64_t)((insn >> 15) & 0x7F) << 3;
            if (offset & 0x200ll) offset |= ~0x3FFll;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t base = reg_or_sp(m, rn);
            uint64_t address = mode == 1 ? base : base + (uint64_t)offset;
            int size = opc ? 8 : 4;
            if (load) {
                write_reg(m, rd, opc, mem_read(m, address, size));
                write_reg(m, rd + 1, opc, mem_read(m, address + (uint64_t)size, size));
            } else {
                mem_write(m, address, size, read_reg(m, rd, opc));
                mem_write(m, address + (uint64_t)size, size, read_reg(m, rd + 1, opc));
            }
            if (mode == 1) write_reg(m, rn, 1, base + (uint64_t)offset);
            else if (mode == 3) write_reg(m, rn, 1, address);
            c->pc = next;
            continue;
        }
        if ((insn & 0x3B000000u) == 0x18000000u) { /* literal load */
            int opc = (insn >> 30) & 3;
            int64_t offset = (int64_t)((insn >> 5) & 0x7FFFFu) << 2;
            if (offset & 0x100000ll) offset |= ~0x1FFFFFll;
            rd = insn & 0x1F;
            uint64_t address = c->pc + (uint64_t)offset;
            if (opc == 0) write_reg(m, rd, 0, (uint32_t)mem_read(m, address, 4));
            else if (opc == 1) write_reg(m, rd, 1, mem_read(m, address, 8));
            else if (opc == 2) write_reg(m, rd, 1, (uint64_t)(int64_t)(int32_t)mem_read(m, address, 4));
            c->pc = next;
            continue;
        }
        if ((insn & 0x3B000000u) == 0x39000000u) { /* load/store unsigned offset */
            int size = (insn >> 30) & 3;
            int opc = (insn >> 22) & 3;
            uint64_t offset = (uint64_t)((insn >> 10) & 0xFFF) << size;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            ldst(m, size, opc, reg_or_sp(m, rn) + offset, rd);
            c->pc = next;
            continue;
        }
        /* load/store register offset */
        if ((insn & 0x3B200C00u) == 0x38200800u) {
            int size = (insn >> 30) & 3;
            int opc = (insn >> 22) & 3;
            rm = (insn >> 16) & 0x1F;
            int option = (insn >> 13) & 7;
            int scale = (insn >> 12) & 1;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t offset = read_reg(m, rm, 1);
            if (option == 2) offset = (uint32_t)offset;
            else if (option == 6) offset = (uint64_t)(int64_t)(int32_t)offset;
            if (scale) offset <<= (option >> 1);
            ldst(m, size, opc, reg_or_sp(m, rn) + offset, rd);
            c->pc = next;
            continue;
        }
        if ((insn & 0x3B200000u) == 0x38000000u) { /* unscaled / pre / post */
            int size = (insn >> 30) & 3;
            int opc = (insn >> 22) & 3;
            int mode = (insn >> 10) & 3;
            int64_t offset = (int64_t)((insn >> 12) & 0x1FF);
            if (offset & 0x100ll) offset |= ~0x1FFll;
            rn = (insn >> 5) & 0x1F;
            rd = insn & 0x1F;
            uint64_t base = reg_or_sp(m, rn);
            uint64_t address = (mode == 1) ? base : base + (uint64_t)offset;
            int bytes = 1 << size;
            if (opc == 0) mem_write(m, address, bytes, read_reg(m, rd, size == 3));
            else {
                uint64_t v = mem_read(m, address, bytes);
                if (opc == 1) write_reg(m, rd, size == 3, v);
                else write_reg(m, rd, 1, (uint64_t)(int64_t)(int8_t)v);
            }
            if (mode == 1) write_reg(m, rn, 1, base + (uint64_t)offset);
            else if (mode == 3) write_reg(m, rn, 1, address);
            c->pc = next;
            continue;
        }
        if ((insn & 0xFFD00000u) == 0xD5100000u) { /* MRS / MSR */
            int read = (insn >> 21) & 1;
            int op0 = (insn >> 19) & 1;
            int op1 = (insn >> 16) & 7;
            int crn = (insn >> 12) & 0xF;
            int crm = (insn >> 8) & 0xF;
            int op2 = (insn >> 5) & 7;
            rd = insn & 0x1F;
            if (read) write_reg(m, rd, 1, sysreg_read(m, op0, op1, crn, crm, op2));
            else sysreg_write(m, op0, op1, crn, crm, op2, read_reg(m, rd, 1));
            c->pc = next;
            continue;
        }
        snprintf(m->fault_reason, sizeof(m->fault_reason),
                 "unimplemented A64 opcode 0x%08X at 0x%llX", insn, (unsigned long long)c->pc);
        aemu_log_printf(m, "[aemu] %s\n", m->fault_reason);
        m->faulted = 1;
        break;
    }
    return executed;
}

int aemu_mmu64_translate(AemuMachine *m, uint64_t va, int write, uint64_t *pa) {
    return translate64(m, va, write, pa);
}
