/* Firmware patching (fallback stages B and C).
 *
 * A vendor image often refuses to boot on virtual hardware because of dm-verity, forced
 * encryption and vendor-only HAL services. These helpers rewrite a copy of fstab and init.rc so the
 * image can run against the engine's virtual devices, and report exactly what changed.
 */
#include "aemu_engine.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

static char *read_text(const char *path, size_t *length) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    fseek(file, 0, SEEK_SET);
    if (size < 0) { fclose(file); return NULL; }
    char *buffer = (char *)malloc((size_t)size + 1);
    if (!buffer) { fclose(file); return NULL; }
    size_t got = fread(buffer, 1, (size_t)size, file);
    buffer[got] = 0;
    fclose(file);
    *length = got;
    return buffer;
}

static int write_text(const char *path, const char *text, size_t length) {
    FILE *file = fopen(path, "wb");
    if (!file) return -1;
    size_t wrote = fwrite(text, 1, length, file);
    fclose(file);
    return wrote == length ? 0 : -1;
}

static int contains_ci(const char *haystack, const char *needle) {
    size_t n = strlen(needle);
    for (const char *p = haystack; *p; p++) {
        size_t i = 0;
        while (i < n && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) i++;
        if (i == n) return 1;
    }
    return 0;
}

int aemu_patch_fstab(const char *path, char *report, size_t report_len) {
    size_t length = 0;
    char *text = read_text(path, &length);
    if (!text) {
        if (report) snprintf(report, report_len, "fstab not found: %s", path ? path : "(null)");
        return -1;
    }
    char *out = (char *)malloc(length + 256);
    if (!out) { free(text); return -1; }
    size_t used = 0;
    int removed_verity = 0, removed_crypt = 0, changed = 0;
    char *line = text;
    while (line && *line) {
        char *end = strchr(line, '\n');
        size_t len = end ? (size_t)(end - line) : strlen(line);
        char saved = end ? *end : 0;
        if (end) *end = 0;
        int drop = 0;
        if (contains_ci(line, "dm-verity") || contains_ci(line, "verify") || contains_ci(line, "avb")) {
            removed_verity++; drop = 1;
        }
        if (contains_ci(line, "forceencrypt") || contains_ci(line, "forcefdeorfbe") ||
            contains_ci(line, "fileencryption")) {
            removed_crypt++; drop = 1;
        }
        if (!drop && strchr(line, '#')) {
            /* keep comments as they are */
        }
        if (!drop) {
            memcpy(out + used, line, len);
            used += len;
            out[used++] = '\n';
        } else {
            changed = 1;
        }
        if (end) *end = saved;
        line = end ? end + 1 : NULL;
    }
    if (changed) {
        /* the engine exposes data and cache as plain ext4, so mount them rw */
        const char *extra = "# aemu: virtual storage\n/dev/block/vda /data ext4 rw,noatime,nosuid,nodev wait\n"
                            "/dev/block/vdb /cache ext4 rw,nosuid,nodev wait\n";
        memcpy(out + used, extra, strlen(extra));
        used += strlen(extra);
        write_text(path, out, used);
    }
    if (report) snprintf(report, report_len,
                         "fstab: removed %d verity/avb entries, %d encryption entries", removed_verity, removed_crypt);
    free(out);
    free(text);
    return 0;
}

int aemu_patch_init_rc(const char *path, char *report, size_t report_len) {
    size_t length = 0;
    char *text = read_text(path, &length);
    if (!text) {
        if (report) snprintf(report, report_len, "init.rc not found: %s", path ? path : "(null)");
        return -1;
    }
    static const char *vendor_services[] = {
        "vendor.camera", "vendor.audio", "vendor.sensors", "vendor.bluetooth",
        "vendor.nfc", "vendor.gps", "vendor.radio", "vendor.thermal", "vendor.light",
    };
    char *out = (char *)malloc(length + 1024);
    if (!out) { free(text); return -1; }
    size_t used = 0;
    int removed = 0;
    char *line = text;
    int in_service = 0;
    int skip_service = 0;
    while (line && *line) {
        char *end = strchr(line, '\n');
        size_t len = end ? (size_t)(end - line) : strlen(line);
        char saved = end ? *end : 0;
        if (end) *end = 0;
        int drop = 0;
        if (strncmp(line, "service ", 8) == 0) {
            skip_service = 0;
            for (size_t i = 0; i < sizeof(vendor_services) / sizeof(vendor_services[0]); i++) {
                if (contains_ci(line, vendor_services[i])) { skip_service = 1; removed++; break; }
            }
            in_service = 1;
        } else if (in_service && (line[0] == ' ' || line[0] == '\t')) {
            drop = skip_service;
        } else {
            in_service = 0;
            skip_service = 0;
        }
        if (skip_service) drop = 1;
        if (!drop) {
            memcpy(out + used, line, len);
            used += len;
            out[used++] = '\n';
        }
        if (end) *end = saved;
        line = end ? end + 1 : NULL;
    }
    const char *extra =
        "# aemu: virtual hardware\n"
        "on boot\n"
        "    setprop ro.hardware.aemu 1\n"
        "    setprop ro.kernel.qemu 1\n"
        "    setprop ro.hardware.egl aemu\n"
        "    setprop ro.hardware.audio.primary aemu\n"
        "    setprop debug.sf.nobootanimation 0\n"
        "service aemu_hal /system/bin/aemu_hal\n"
        "    class core\n"
        "    oneshot\n";
    memcpy(out + used, extra, strlen(extra));
    used += strlen(extra);
    write_text(path, out, used);
    if (report) snprintf(report, report_len, "init.rc: removed %d vendor HAL services, installed virtual HALs", removed);
    free(out);
    free(text);
    return 0;
}
