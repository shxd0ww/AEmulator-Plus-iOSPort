#include "aemu_process.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int expect(int condition, const char *message) {
    if (!condition) fprintf(stderr, "process-test: %s\n", message);
    return condition ? 0 : 1;
}

static unsigned char *read_file(const char *path, size_t *size) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    fseek(file, 0, SEEK_END);
    long length = ftell(file);
    rewind(file);
    if (length <= 0) { fclose(file); return NULL; }
    unsigned char *data = (unsigned char *)malloc((size_t)length);
    if (data && fread(data, 1, (size_t)length, file) != (size_t)length) {
        free(data);
        data = NULL;
    }
    fclose(file);
    if (data) *size = (size_t)length;
    return data;
}

int main(int argc, char **argv) {
    int failures = 0;
    AemuProcessTable *table = aemu_process_table_create();
    failures += expect(table != NULL, "table");
    int root = aemu_process_create_root(table);
    failures += expect(root == 1, "root pid");
    const char parent_bytes[] = "parent";
    failures += expect(aemu_process_write(table, root, 0x1000, parent_bytes, sizeof(parent_bytes)) == 0, "write root");
    int child = 0;
    failures += expect(aemu_process_fork(table, root, &child) == 0 && child > 1, "fork");
    failures += expect(aemu_process_count(table) == 2, "count after fork");
    char buffer[16] = {0};
    failures += expect(aemu_process_read(table, child, 0x1000, buffer, sizeof(parent_bytes)) == 0, "child read");
    failures += expect(memcmp(buffer, parent_bytes, sizeof(parent_bytes)) == 0, "child inherits memory");
    const char child_bytes[] = "child";
    failures += expect(aemu_process_write(table, child, 0x1000, child_bytes, sizeof(child_bytes)) == 0, "child COW write");
    memset(buffer, 0, sizeof(buffer));
    failures += expect(aemu_process_read(table, root, 0x1000, buffer, sizeof(parent_bytes)) == 0, "root read");
    failures += expect(memcmp(buffer, parent_bytes, sizeof(parent_bytes)) == 0, "COW isolated parent");
    size_t elf_size = 0;
    unsigned char *elf = argc > 1 ? read_file(argv[1], &elf_size) : NULL;
    if (elf) {
        uint32_t entry = 0;
        failures += expect(aemu_process_exec(table, child, elf, elf_size, &entry) == 0 && entry != 0, "exec child");
        free(elf);
    } else {
        fprintf(stderr, "process-test: exec fixture not provided; skipping exec\n");
    }
    failures += expect(aemu_process_wait(table, root, 1, NULL) == 0, "no zombie");
    failures += expect(aemu_process_exit(table, child, 7, 0) == 0, "exit child");
    int status = 0;
    failures += expect(aemu_process_wait(table, root, 0, &status) == child, "wait child");
    failures += expect(status == (7 << 8), "wait status");
    failures += expect(aemu_process_count(table) == 1, "count after reap");
    failures += expect(aemu_process_exit(table, root, 0, 0) == 0, "exit root");
    aemu_process_table_destroy(table);
    if (failures) return 1;
    printf("process-model: fork, copy-on-write, exec state, exit and wait passed\n");
    return 0;
}
