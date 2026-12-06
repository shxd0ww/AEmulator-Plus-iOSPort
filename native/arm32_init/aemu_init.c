#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static int logfd = -1;

static void klog(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (logfd >= 0) { (void)write(logfd, buf, (size_t)n); }
    (void)write(STDOUT_FILENO, buf, (size_t)n);
}

static void mkdir_p(const char *path, mode_t mode) {
    char tmp[256];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        (void)mkdir(tmp, mode);
        *p = '/';
    }
    (void)mkdir(tmp, mode);
}

static int mount_if_needed(const char *source, const char *target, const char *type,
                           unsigned long flags, const char *data) {
    if (mount(source, target, type, flags, data) == 0) return 0;
    if (errno == EBUSY) return 0;
    klog("aemu-init: mount %s -> %s (%s) failed: %s\n", source, target, type, strerror(errno));
    return -1;
}

static void make_misc_node(const char *name, mode_t mode) {
    char sys[128], dev[128];
    snprintf(sys, sizeof(sys), "/sys/class/misc/%s/dev", name);
    snprintf(dev, sizeof(dev), "/dev/%s", name);
    FILE *f = fopen(sys, "r");
    if (!f) return;
    unsigned major_no = 0, minor_no = 0;
    if (fscanf(f, "%u:%u", &major_no, &minor_no) == 2) {
        (void)mknod(dev, S_IFCHR | mode, makedev(major_no, minor_no));
        (void)chmod(dev, mode);
    }
    fclose(f);
}

static int wait_for(const char *path, int seconds) {
    for (int i = 0; i < seconds * 10; i++) {
        if (access(path, F_OK) == 0) return 0;
        usleep(100000);
    }
    return -1;
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;

    logfd = open("/dev/kmsg", O_WRONLY | O_CLOEXEC);
    klog("aemu-init: stage=userspace\n");

    mkdir_p("/dev", 0755);
    mkdir_p("/proc", 0755);
    mkdir_p("/sys", 0755);
    mkdir_p("/system", 0755);
    mkdir_p("/data", 0771);
    mkdir_p("/cache", 0770);
    mkdir_p("/mnt/sdcard", 0775);
    mkdir_p("/dev/graphics", 0755);

    mount_if_needed("devtmpfs", "/dev", "devtmpfs", 0, "mode=0755");
    mount_if_needed("proc", "/proc", "proc", 0, NULL);
    mount_if_needed("sysfs", "/sys", "sysfs", 0, NULL);
    mount_if_needed("tmpfs", "/data", "tmpfs", 0, "mode=0771");
    mount_if_needed("tmpfs", "/cache", "tmpfs", 0, "mode=0770");
    mount_if_needed("tmpfs", "/mnt/sdcard", "tmpfs", 0, "mode=0775");

    if (wait_for("/dev/vda", 15) != 0) {
        klog("aemu-init: stage=failed reason=no-system-block-device\n");
        for (;;) sleep(3600);
    }

    int mounted = 0;
    const char *types[] = {"ext4", "ext3", "ext2"};
    for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); i++) {
        if (mount("/dev/vda", "/system", types[i], MS_RDONLY, "") == 0) {
            mounted = 1;
            klog("aemu-init: stage=system-mounted type=%s\n", types[i]);
            break;
        }
    }
    if (!mounted) {
        klog("aemu-init: stage=failed reason=system-mount-failed errno=%d (%s)\n", errno, strerror(errno));
        for (;;) sleep(3600);
    }

    (void)chmod("/dev", 0755);
    (void)symlink("/dev/fb0", "/dev/graphics/fb0");
    (void)symlink("/dev/fb0", "/dev/graphics/fb1");
    make_misc_node("ashmem", 0666);
    make_misc_node("binder", 0666);
    make_misc_node("ion", 0666);

    if (access("/dev/fb0", F_OK) == 0) {
        klog("aemu-init: stage=fb0-present\n");
    } else {
        klog("aemu-init: stage=fb0-missing\n");
    }
    if (access("/init-android", X_OK) != 0) {
        klog("aemu-init: stage=failed reason=no-android-init\n");
        for (;;) sleep(3600);
    }

    setenv("PATH", "/sbin:/system/sbin:/system/bin:/system/xbin", 1);
    setenv("ANDROID_ROOT", "/system", 1);
    setenv("ANDROID_DATA", "/data", 1);
    setenv("ANDROID_ASSETS", "/system/app", 1);
    setenv("EXTERNAL_STORAGE", "/mnt/sdcard", 1);
    setenv("ASEC_MOUNTPOINT", "/mnt/asec", 1);
    setenv("LOOP_MOUNTPOINT", "/mnt/obb", 1);
    setenv("BOOTCLASSPATH",
           "/system/framework/core.jar:/system/framework/bouncycastle.jar:"
           "/system/framework/ext.jar:/system/framework/framework.jar:"
           "/system/framework/android.policy.jar:/system/framework/services.jar:"
           "/system/framework/core-junit.jar", 1);
    setenv("ANDROID_BOOTLOGO", "1", 1);
    klog("aemu-init: stage=exec-android-init\n");
    char *args[] = {"/init", NULL};
    execv("/init-android", args);
    klog("aemu-init: stage=failed reason=exec-android-init errno=%d (%s)\n", errno, strerror(errno));
    for (;;) sleep(3600);
}
