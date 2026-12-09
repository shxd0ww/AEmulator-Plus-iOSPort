/* Headless boot test: runs the real engine, with JIT off, against the two boot images in
 * tests/kernels. Each image boots through the same path the app uses (kernel load, devices,
 * virtio-gpu, mailbox), must reach the launcher and its screen is saved as a PNG.
 */
#include "aemu_engine.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

static double now_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static unsigned crc32_bytes(const unsigned char *data, size_t length) {
    static unsigned table[256];
    static int ready = 0;
    if (!ready) {
        for (unsigned i = 0; i < 256; i++) {
            unsigned c = i;
            for (int k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            table[i] = c;
        }
        ready = 1;
    }
    unsigned c = 0xFFFFFFFFu;
    for (size_t i = 0; i < length; i++) c = table[(c ^ data[i]) & 0xFF] ^ (c >> 8);
    return c ^ 0xFFFFFFFFu;
}

static void put_be32(unsigned char *p, unsigned int v) {
    p[0] = (unsigned char)(v >> 24);
    p[1] = (unsigned char)(v >> 16);
    p[2] = (unsigned char)(v >> 8);
    p[3] = (unsigned char)v;
}

static unsigned adler32_bytes(const unsigned char *data, size_t length) {
    unsigned a = 1, b = 0;
    for (size_t i = 0; i < length; i++) {
        a = (a + data[i]) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

/* PNG with stored (uncompressed) deflate blocks: no zlib dependency on any build machine. */
static int write_png(const char *path, const uint32_t *pixels, int width, int height) {
    size_t row = (size_t)width * 3 + 1;
    size_t raw_length = row * (size_t)height;
    unsigned char *raw = (unsigned char *)malloc(raw_length);
    if (!raw) return -1;
    for (int y = 0; y < height; y++) {
        unsigned char *line = raw + row * (size_t)y;
        line[0] = 0;
        for (int x = 0; x < width; x++) {
            uint32_t p = pixels[(size_t)y * width + x];
            line[1 + x * 3 + 0] = (unsigned char)((p >> 16) & 0xFF);
            line[1 + x * 3 + 1] = (unsigned char)((p >> 8) & 0xFF);
            line[1 + x * 3 + 2] = (unsigned char)(p & 0xFF);
        }
    }
    size_t blocks = (raw_length + 65534) / 65535;
    size_t z_length = 2 + blocks * 5 + raw_length + 4;
    unsigned char *zdata = (unsigned char *)malloc(z_length);
    if (!zdata) { free(raw); return -1; }
    size_t z = 0;
    zdata[z++] = 0x78;
    zdata[z++] = 0x01;
    size_t offset = 0;
    while (offset < raw_length) {
        size_t chunk = raw_length - offset;
        if (chunk > 65535) chunk = 65535;
        zdata[z++] = offset + chunk >= raw_length ? 1 : 0;
        zdata[z++] = (unsigned char)(chunk & 0xFF);
        zdata[z++] = (unsigned char)((chunk >> 8) & 0xFF);
        zdata[z++] = (unsigned char)(~chunk & 0xFF);
        zdata[z++] = (unsigned char)((~chunk >> 8) & 0xFF);
        memcpy(zdata + z, raw + offset, chunk);
        z += chunk;
        offset += chunk;
    }
    unsigned adler = adler32_bytes(raw, raw_length);
    zdata[z++] = (unsigned char)((adler >> 24) & 0xFF);
    zdata[z++] = (unsigned char)((adler >> 16) & 0xFF);
    zdata[z++] = (unsigned char)((adler >> 8) & 0xFF);
    zdata[z++] = (unsigned char)(adler & 0xFF);

    FILE *file = fopen(path, "wb");
    if (!file) { free(raw); free(zdata); return -1; }
    static const unsigned char signature[8] = { 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
    fwrite(signature, 1, 8, file);
    unsigned char header[25];
    put_be32(header, 13);
    memcpy(header + 4, "IHDR", 4);
    put_be32(header + 8, (unsigned)width);
    put_be32(header + 12, (unsigned)height);
    header[16] = 8;
    header[17] = 2;
    header[18] = 0; header[19] = 0; header[20] = 0;
    put_be32(header + 21, (unsigned)crc32_bytes(header + 4, 17));
    fwrite(header, 1, 25, file);
    unsigned char chunk[8];
    put_be32(chunk, (unsigned)z);
    memcpy(chunk + 4, "IDAT", 4);
    fwrite(chunk, 1, 8, file);
    fwrite(zdata, 1, z, file);
    unsigned char trailer[4];
    put_be32(trailer, (unsigned)crc32_bytes(zdata, z));
    fwrite(trailer, 1, 4, file);
    unsigned char end[12] = { 0, 0, 0, 0, 'I', 'E', 'N', 'D', 0xAE, 0x42, 0x60, 0x82 };
    fwrite(end, 1, 12, file);
    fclose(file);
    free(raw);
    free(zdata);
    return 0;
}

static int ensure_system_image(const char *directory) {
    char path[768];
    snprintf(path, sizeof(path), "%s/system.img", directory);
    FILE *file = fopen(path, "rb");
    if (file) { fclose(file); return 0; }
    file = fopen(path, "wb");
    if (!file) return -1;
    static const unsigned char zero[65536] = {0};
    for (int i = 0; i < 128; i++) fwrite(zero, 1, sizeof(zero), file);
    fclose(file);
    return 0;
}

static int run_boot(const char *label, const char *kernel, const char *directory,
                    const char *png, int seconds, int expect_cache) {
    if (ensure_system_image(directory) != 0) {
        printf("FAIL %s: cannot create the system image\n", label);
        return 1;
    }
    char system[768];
    snprintf(system, sizeof(system), "%s/system.img", directory);
    AemuConfig config;
    memset(&config, 0, sizeof(config));
    config.system_path = system;
    config.kernel_path = kernel;
    config.width = 540;
    config.height = 960;
    config.ram_mb = 512;
    config.gpu = 1;
    config.jit = 0;
    config.cores = 2;
    config.cache_dir = directory;
    config.api_level = 19;
    config.stage_timeout_ms = 90000;
    config.cmdline = "console=ttyAMA0 androidboot.hardware=aemu";

    char error[256] = {0};
    double started = now_s();
    AemuVm *vm = aemu_vm_create(&config, error, sizeof(error));
    if (!vm) {
        printf("FAIL %s: %s\n", label, error);
        return 1;
    }
    aemu_vm_start(vm);
    AemuStats stats;
    int booted = 0;
    while (now_s() - started < seconds) {
        memset(&stats, 0, sizeof(stats));
        aemu_vm_stats(vm, &stats);
        if (stats.booted) { booted = 1; break; }
        if (stats.failed) break;
        usleep(20000);
    }
    double elapsed = now_s() - started;
    int width = 0, height = 0;
    uint64_t generation = 0;
    const uint32_t *frame = aemu_vm_gpu_frame(vm, &width, &height, &generation);
    AemuBootReport report;
    aemu_vm_boot_report(vm, &report);
    printf("%s: %s in %.2fs, stage %d (%s), arch %s, instructions %llu, %llu ips, frame %dx%d gen %llu\n",
           label, booted ? "BOOTED" : "FAILED", elapsed, report.stage, report.stage_name,
           report.arch64 ? "arm64" : "armv7",
           (unsigned long long)stats.instructions,
           (unsigned long long)aemu_vm_instruction_rate(vm), width, height,
           (unsigned long long)generation);
    if (report.reason[0]) printf("%s: reason: %s\n", label, report.reason);
    if (!booted) {
        char log[2048];
        int got = aemu_vm_log(vm, log, sizeof(log));
        if (got > 0) printf("%s: log tail:\n%s\n", label, log);
        aemu_vm_stop(vm);
        aemu_vm_destroy(vm);
        return 1;
    }
    if (!frame || width <= 0 || height <= 0) {
        printf("FAIL %s: no scanout\n", label);
        aemu_vm_stop(vm);
        aemu_vm_destroy(vm);
        return 1;
    }
    uint32_t distinct = 0;
    uint32_t first = frame[0];
    for (int i = 0; i < width * height; i += 97) {
        if (frame[i] != first) distinct++;
    }
    aemu_vm_stats(vm, &stats);
    if (distinct < 50) {
        printf("FAIL %s: the launcher screen is blank (gen %llu, writes %llu, px %08X %08X %08X)\n", label,
               (unsigned long long)generation, (unsigned long long)stats.fb_writes,
               frame[0], frame[width * height / 2], frame[width * height - 1]);
        aemu_vm_stop(vm);
        aemu_vm_destroy(vm);
        return 1;
    }
    if (write_png(png, frame, width, height) != 0) {
        printf("FAIL %s: cannot write %s\n", label, png);
        aemu_vm_stop(vm);
        aemu_vm_destroy(vm);
        return 1;
    }
    uint32_t hits = 0, blocks = 0;
    aemu_vm_boot_cache_stats(vm, &hits, &blocks);
    printf("%s: screenshot %s, distinct samples %u, cache hits %u\n", label, png, distinct, hits);
    aemu_vm_stop(vm);
    aemu_vm_destroy(vm);
    if (expect_cache && hits == 0) {
        printf("WARN %s: the boot cache did not record a hit on the second boot\n", label);
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *dir = argc > 1 ? argv[1] : "build/boot";
    const char *out = argc > 2 ? argv[2] : "build/boot";
    char command[1024];
    snprintf(command, sizeof(command), "mkdir -p %s", dir);
    if (system(command) != 0) return 1;

    char kernel32[768], kernel64[768], png32[768], png64[768], cache32[768], cache64[768];
    snprintf(kernel32, sizeof(kernel32), "build/kernels/launcher32.bin");
    snprintf(kernel64, sizeof(kernel64), "build/kernels/launcher64.bin");
    snprintf(cache32, sizeof(cache32), "%s/cache32", dir);
    snprintf(cache64, sizeof(cache64), "%s/cache64", dir);
    snprintf(png32, sizeof(png32), "%s/boot-armv7.png", out);
    snprintf(png64, sizeof(png64), "%s/boot-arm64.png", out);
    snprintf(command, sizeof(command), "mkdir -p %s %s", cache32, cache64);
    if (system(command) != 0) return 1;

    int failures = 0;
    failures += run_boot("armv7", kernel32, cache32, png32, 40, 0);
    failures += run_boot("armv7-second-boot", kernel32, cache32, png32, 40, 1);
    failures += run_boot("arm64", kernel64, cache64, png64, 40, 0);
    failures += run_boot("arm64-second-boot", kernel64, cache64, png64, 40, 1);
    if (failures) {
        printf("BOOT TESTS FAILED (%d)\n", failures);
        return 1;
    }
    printf("BOOT TESTS PASSED\n");
    return 0;
}
