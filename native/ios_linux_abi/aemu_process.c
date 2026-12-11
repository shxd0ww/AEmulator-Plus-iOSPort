#include "aemu_process.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint8_t *bytes;
    int references;
} AemuPage;

typedef struct {
    int pid;
    int parent;
    AemuProcessState state;
    int status;
    int signal;
    uint32_t entry;
    uint32_t brk;
    AemuPage *pages[AEMU_GUEST_PAGES];
} AemuProcess;

struct AemuProcessTable {
    AemuProcess processes[AEMU_MAX_PROCESSES];
    int next_pid;
    int root;
};

static AemuProcess *find(AemuProcessTable *table, int pid) {
    if (!table || pid <= 0) return NULL;
    for (int i = 0; i < AEMU_MAX_PROCESSES; i++) {
        if (table->processes[i].state != AEMU_PROCESS_FREE && table->processes[i].pid == pid)
            return &table->processes[i];
    }
    return NULL;
}

static void release_pages(AemuProcess *process) {
    for (uint32_t i = 0; i < AEMU_GUEST_PAGES; i++) {
        AemuPage *page = process->pages[i];
        if (!page) continue;
        if (--page->references == 0) {
            free(page->bytes);
            free(page);
        }
        process->pages[i] = NULL;
    }
}

static AemuPage *writable_page(AemuProcess *process, uint32_t index) {
    if (index >= AEMU_GUEST_PAGES) return NULL;
    AemuPage *page = process->pages[index];
    if (!page) {
        page = (AemuPage *)calloc(1, sizeof(*page));
        if (!page) return NULL;
        page->bytes = (uint8_t *)calloc(1, AEMU_GUEST_PAGE_SIZE);
        if (!page->bytes) { free(page); return NULL; }
        page->references = 1;
        process->pages[index] = page;
        return page;
    }
    if (page->references == 1) return page;
    AemuPage *copy = (AemuPage *)calloc(1, sizeof(*copy));
    if (!copy) return NULL;
    copy->bytes = (uint8_t *)malloc(AEMU_GUEST_PAGE_SIZE);
    if (!copy->bytes) { free(copy); return NULL; }
    memcpy(copy->bytes, page->bytes, AEMU_GUEST_PAGE_SIZE);
    copy->references = 1;
    page->references--;
    process->pages[index] = copy;
    return copy;
}

AemuProcessTable *aemu_process_table_create(void) {
    AemuProcessTable *table = (AemuProcessTable *)calloc(1, sizeof(*table));
    if (!table) return NULL;
    table->next_pid = 2;
    table->root = -1;
    return table;
}

void aemu_process_table_destroy(AemuProcessTable *table) {
    if (!table) return;
    for (int i = 0; i < AEMU_MAX_PROCESSES; i++) {
        if (table->processes[i].state != AEMU_PROCESS_FREE) release_pages(&table->processes[i]);
    }
    free(table);
}

static AemuProcess *allocate(AemuProcessTable *table) {
    for (int i = 0; i < AEMU_MAX_PROCESSES; i++) {
        if (table->processes[i].state == AEMU_PROCESS_FREE) return &table->processes[i];
    }
    return NULL;
}

int aemu_process_create_root(AemuProcessTable *table) {
    if (!table || table->root >= 0) return -EEXIST;
    AemuProcess *process = allocate(table);
    if (!process) return -EAGAIN;
    memset(process, 0, sizeof(*process));
    process->pid = 1;
    process->parent = 0;
    process->state = AEMU_PROCESS_RUNNING;
    process->brk = 0;
    table->root = 1;
    return 1;
}

int aemu_process_fork(AemuProcessTable *table, int parent_pid, int *child_out) {
    AemuProcess *parent = find(table, parent_pid);
    if (!parent || !child_out) return -ESRCH;
    AemuProcess *child = allocate(table);
    if (!child) return -EAGAIN;
    memset(child, 0, sizeof(*child));
    child->pid = table->next_pid++;
    child->parent = parent_pid;
    child->state = AEMU_PROCESS_RUNNABLE;
    child->entry = parent->entry;
    child->brk = parent->brk;
    for (uint32_t i = 0; i < AEMU_GUEST_PAGES; i++) {
        child->pages[i] = parent->pages[i];
        if (child->pages[i]) child->pages[i]->references++;
    }
    *child_out = child->pid;
    return 0;
}

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

int aemu_process_exec(AemuProcessTable *table, int pid, const uint8_t *elf, size_t elf_size,
                      uint32_t *entry_out) {
    AemuProcess *process = find(table, pid);
    if (!process || !elf || elf_size < 52) return -EINVAL;
    if (memcmp(elf, "\177ELF", 4) != 0 || elf[4] != 1 || elf[5] != 1 || elf[6] != 1)
        return -ENOEXEC;
    if (rd16(elf + 18) != 40) return -ENOEXEC;
    uint32_t phoff = rd32(elf + 28);
    uint16_t phentsize = rd16(elf + 42);
    uint16_t phnum = rd16(elf + 44);
    if (phentsize < 32 || phnum == 0 || phnum > 128) return -ENOEXEC;
    if ((uint64_t)phoff + (uint64_t)phentsize * phnum > elf_size) return -ENOEXEC;

    release_pages(process);
    process->entry = rd32(elf + 24);
    process->brk = 0;
    for (uint16_t i = 0; i < phnum; i++) {
        const uint8_t *ph = elf + phoff + (size_t)i * phentsize;
        if (rd32(ph) != 1) continue;
        uint32_t offset = rd32(ph + 4);
        uint32_t vaddr = rd32(ph + 8);
        uint32_t filesz = rd32(ph + 16);
        uint32_t memsz = rd32(ph + 20);
        if (filesz > memsz || (uint64_t)offset + filesz > elf_size) return -ENOEXEC;
        if ((uint64_t)vaddr + memsz > AEMU_GUEST_WINDOW) return -ENOMEM;
        if (vaddr + memsz > process->brk) process->brk = vaddr + memsz;
        for (uint32_t at = 0; at < memsz; at++) {
            uint32_t address = vaddr + at;
            AemuPage *page = writable_page(process, address / AEMU_GUEST_PAGE_SIZE);
            if (!page) return -ENOMEM;
            page->bytes[address % AEMU_GUEST_PAGE_SIZE] = at < filesz ? elf[offset + at] : 0;
        }
    }
    if (entry_out) *entry_out = process->entry;
    return 0;
}

int aemu_process_read(AemuProcessTable *table, int pid, uint32_t address, void *buffer, size_t length) {
    AemuProcess *process = find(table, pid);
    if (!process || (!buffer && length)) return -EFAULT;
    uint8_t *out = (uint8_t *)buffer;
    while (length) {
        if (address >= AEMU_GUEST_WINDOW) return -EFAULT;
        uint32_t index = address / AEMU_GUEST_PAGE_SIZE;
        uint32_t offset = address % AEMU_GUEST_PAGE_SIZE;
        size_t chunk = AEMU_GUEST_PAGE_SIZE - offset;
        if (chunk > length) chunk = length;
        AemuPage *page = process->pages[index];
        if (page) memcpy(out, page->bytes + offset, chunk);
        else memset(out, 0, chunk);
        out += chunk;
        address += (uint32_t)chunk;
        length -= chunk;
    }
    return 0;
}

int aemu_process_write(AemuProcessTable *table, int pid, uint32_t address, const void *buffer, size_t length) {
    AemuProcess *process = find(table, pid);
    if (!process || (!buffer && length)) return -EFAULT;
    const uint8_t *in = (const uint8_t *)buffer;
    while (length) {
        if (address >= AEMU_GUEST_WINDOW) return -EFAULT;
        uint32_t index = address / AEMU_GUEST_PAGE_SIZE;
        uint32_t offset = address % AEMU_GUEST_PAGE_SIZE;
        size_t chunk = AEMU_GUEST_PAGE_SIZE - offset;
        if (chunk > length) chunk = length;
        AemuPage *page = writable_page(process, index);
        if (!page) return -ENOMEM;
        memcpy(page->bytes + offset, in, chunk);
        in += chunk;
        address += (uint32_t)chunk;
        length -= chunk;
    }
    return 0;
}

int aemu_process_exit(AemuProcessTable *table, int pid, int status, int signal) {
    AemuProcess *process = find(table, pid);
    if (!process) return -ESRCH;
    process->state = AEMU_PROCESS_ZOMBIE;
    process->status = status;
    process->signal = signal;
    return 0;
}

int aemu_process_wait(AemuProcessTable *table, int parent, int nohang, int *status_out) {
    if (!table) return -EINVAL;
    for (int i = 0; i < AEMU_MAX_PROCESSES; i++) {
        AemuProcess *child = &table->processes[i];
        if (child->state != AEMU_PROCESS_ZOMBIE || child->parent != parent) continue;
        int pid = child->pid;
        if (status_out) *status_out = child->signal ? (child->signal & 0x7f) : ((child->status & 0xff) << 8);
        release_pages(child);
        memset(child, 0, sizeof(*child));
        return pid;
    }
    return nohang ? 0 : -ECHILD;
}

int aemu_process_state(AemuProcessTable *table, int pid) {
    AemuProcess *process = find(table, pid);
    return process ? (int)process->state : -ESRCH;
}

int aemu_process_parent(AemuProcessTable *table, int pid) {
    AemuProcess *process = find(table, pid);
    return process ? process->parent : -ESRCH;
}

int aemu_process_count(AemuProcessTable *table) {
    if (!table) return 0;
    int count = 0;
    for (int i = 0; i < AEMU_MAX_PROCESSES; i++)
        if (table->processes[i].state != AEMU_PROCESS_FREE) count++;
    return count;
}
