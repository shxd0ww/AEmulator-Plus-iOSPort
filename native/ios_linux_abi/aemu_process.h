#ifndef AEMU_PROCESS_H
#define AEMU_PROCESS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AEMU_MAX_PROCESSES 64
#define AEMU_GUEST_PAGE_SIZE 4096u
#define AEMU_GUEST_PAGES 4096u
#define AEMU_GUEST_WINDOW (AEMU_GUEST_PAGE_SIZE * AEMU_GUEST_PAGES)

typedef enum {
    AEMU_PROCESS_FREE = 0,
    AEMU_PROCESS_RUNNABLE,
    AEMU_PROCESS_RUNNING,
    AEMU_PROCESS_WAITING,
    AEMU_PROCESS_ZOMBIE,
} AemuProcessState;

typedef struct AemuProcessTable AemuProcessTable;

AemuProcessTable *aemu_process_table_create(void);
void aemu_process_table_destroy(AemuProcessTable *table);

int aemu_process_create_root(AemuProcessTable *table);
int aemu_process_fork(AemuProcessTable *table, int parent, int *child);
int aemu_process_exec(AemuProcessTable *table, int pid, const uint8_t *elf, size_t elf_size,
                      uint32_t *entry_out);
int aemu_process_read(AemuProcessTable *table, int pid, uint32_t address, void *buffer, size_t length);
int aemu_process_write(AemuProcessTable *table, int pid, uint32_t address, const void *buffer, size_t length);
int aemu_process_exit(AemuProcessTable *table, int pid, int status, int signal);
/* Returns child pid, 0 when no child is ready, or a negative errno. */
int aemu_process_wait(AemuProcessTable *table, int parent, int nohang, int *status_out);
int aemu_process_state(AemuProcessTable *table, int pid);
int aemu_process_parent(AemuProcessTable *table, int pid);
int aemu_process_count(AemuProcessTable *table);

#ifdef __cplusplus
}
#endif

#endif
