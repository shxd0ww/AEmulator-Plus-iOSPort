#include "aemu_ios.h"
#include "aemu_binder.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    char output[256];
    size_t output_length;
    int log_count;
    int status_count;
} Capture;

static void on_output(void *user, const char *bytes, size_t length) {
    Capture *capture = (Capture *)user;
    size_t room = sizeof(capture->output) - capture->output_length - 1;
    if (length > room) length = room;
    memcpy(capture->output + capture->output_length, bytes, length);
    capture->output_length += length;
    capture->output[capture->output_length] = 0;
}

static void on_log(void *user, const char *message) {
    (void)message;
    ((Capture *)user)->log_count++;
}

static void on_status(void *user, const char *message) {
    (void)message;
    ((Capture *)user)->status_count++;
}

static unsigned char *read_file(const char *path, size_t *size) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    if (fseek(file, 0, SEEK_END) != 0) { fclose(file); return NULL; }
    long length = ftell(file);
    if (length <= 0) { fclose(file); return NULL; }
    rewind(file);
    unsigned char *data = (unsigned char *)malloc((size_t)length);
    if (!data) { fclose(file); return NULL; }
    if (fread(data, 1, (size_t)length, file) != (size_t)length) {
        free(data);
        fclose(file);
        return NULL;
    }
    fclose(file);
    *size = (size_t)length;
    return data;
}

static int run_once(const unsigned char *elf, size_t size, int use_jit, int iteration,
                    const char *sandbox, const char *expected) {
    Capture capture;
    memset(&capture, 0, sizeof(capture));
    aemu_config config;
    memset(&config, 0, sizeof(config));
    config.elf = elf;
    config.elf_size = size;
    config.use_jit = use_jit;
    config.sandbox_root = sandbox;
    aemu_callbacks callbacks = { &capture, on_output, on_log, on_status };

    int result = aemu_run(&config, &callbacks);
    printf("mode=%s iteration=%d exit=%d output=%s", use_jit ? "jit" : "interpreter", iteration, result, capture.output);
    if (result != 0) {
        printf("error=%s\n", aemu_last_error());
        return 1;
    }
    if (strcmp(capture.output, expected) != 0) {
        printf("expected %s output\n", expected);
        return 1;
    }
    if (capture.log_count == 0 || capture.status_count == 0) {
        printf("missing log/status callback\n");
        return 1;
    }
    return 0;
}

static int binder_transport_test(void) {
    AemuBinderPair pair = {-1, -1};
    if (aemu_binder_pair(&pair) != 0) return 1;
    const char message[] = "binder-transport";
    int sent = aemu_binder_send(pair.guest_fd, message, sizeof(message));
    char received[32] = {0};
    int got = aemu_binder_receive(pair.daemon_fd, received, sizeof(received));
    aemu_binder_close(&pair);
    return sent == (int)sizeof(message) && got == (int)sizeof(message) && strcmp(message, received) == 0 ? 0 : 1;
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : "hello_arm.elf";
    size_t size = 0;
    unsigned char *elf = read_file(path, &size);
    if (!elf) {
        fprintf(stderr, "cannot read %s\n", path);
        return 2;
    }
    int failures = 0;
    failures += run_once(elf, size, 1, 1, NULL, "hello\n");
    failures += run_once(elf, size, 1, 2, NULL, "hello\n");
    failures += run_once(elf, size, 0, 1, NULL, "hello\n");
    failures += run_once(elf, size, 0, 2, NULL, "hello\n");
    free(elf);

    const char *sandbox = argc > 2 ? argv[2] : "native/ios_linux_abi/tests/sandbox";
    size_t path_size = 0;
    unsigned char *path_elf = read_file("native/ios_linux_abi/tests/path_test.elf", &path_size);
    if (!path_elf) {
        fprintf(stderr, "cannot read path_test.elf\n");
        return 2;
    }
    failures += run_once(path_elf, path_size, 1, 1, sandbox, "sandbox\n");
    failures += run_once(path_elf, path_size, 1, 2, sandbox, "sandbox\n");
    failures += run_once(path_elf, path_size, 0, 1, sandbox, "sandbox\n");
    failures += run_once(path_elf, path_size, 0, 2, sandbox, "sandbox\n");
    free(path_elf);

    failures += binder_transport_test();
    if (failures) {
        fprintf(stderr, "%d engine checks failed\n", failures);
        return 1;
    }
    printf("phase-0: JIT and interpreter passed twice\n");
    printf("phase-1: sandboxed openat/read/write passed twice\n");
    printf("phase-2: binder message-boundary transport passed\n");
    return 0;
}
