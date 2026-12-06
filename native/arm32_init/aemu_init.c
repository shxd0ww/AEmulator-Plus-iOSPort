#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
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


struct aemu_binderfs_device {
    char name[256];
    unsigned int major;
    unsigned int minor;
};
#define AEMU_BINDER_CTL_ADD _IOWR('b', 1, struct aemu_binderfs_device)

static void setup_binderfs(void) {
    int control = open("/dev/binderfs/binder-control", O_RDWR | O_CLOEXEC);
    if (control < 0) {
        klog("aemu-init: binderfs control missing: %s\n", strerror(errno));
        return;
    }
    const char *names[] = {"binder", "hwbinder", "vndbinder"};
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        struct aemu_binderfs_device device;
        memset(&device, 0, sizeof(device));
        snprintf(device.name, sizeof(device.name), "%s", names[i]);
        if (ioctl(control, AEMU_BINDER_CTL_ADD, &device) != 0 && errno != EEXIST) {
            klog("aemu-init: binderfs add %s failed: %s\n", names[i], strerror(errno));
            continue;
        }
        char path[128], target[128];
        snprintf(path, sizeof(path), "/dev/%s", names[i]);
        snprintf(target, sizeof(target), "/dev/binderfs/%s", names[i]);
        (void)unlink(path);
        if (symlink(target, path) != 0)
            klog("aemu-init: binderfs symlink %s failed: %s\n", names[i], strerror(errno));
        else
            klog("aemu-init: binderfs %s -> %s\n", names[i], target);
    }
    close(control);
}

static void make_misc_node(const char *name, mode_t mode) {
    char sys[128], dev[128];
    snprintf(sys, sizeof(sys), "/sys/class/misc/%s/dev", name);
    snprintf(dev, sizeof(dev), "/dev/%s", name);
    FILE *f = fopen(sys, "r");
    if (!f) {
        klog("aemu-init: misc node %s missing\n", name);
        return;
    }
    unsigned major_no = 0, minor_no = 0;
    if (fscanf(f, "%u:%u", &major_no, &minor_no) == 2) {
        (void)mknod(dev, S_IFCHR | mode, makedev(major_no, minor_no));
        (void)chmod(dev, mode);
        klog("aemu-init: misc node %s=%u:%u\n", name, major_no, minor_no);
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

static int run_ueventd(void) {
    mkdir_p("/dev", 0755);
    int fd = open("/dev/.coldboot_done", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) close(fd);
    klog("aemu-ueventd: stage=coldboot-done\n");
    for (;;) sleep(3600);
}

int main(int argc, char **argv) {
    (void)argc;
    if (strstr(argv[0], "ueventd")) return run_ueventd();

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
    mkdir_p("/dev/socket", 0755);
    mkdir_p("/dev/__properties__", 0755);
    mkdir_p("/dev/properties", 0755);
    mkdir_p("/dev/binderfs", 0755);
    mkdir_p("/data/property", 0700);
    if (mount("binder", "/dev/binderfs", "binder", 0, NULL) != 0 && errno != EBUSY)
        klog("aemu-init: binderfs mount failed: %s\n", strerror(errno));
    setup_binderfs();
    if (access("/dev/console", F_OK) != 0) (void)mknod("/dev/console", S_IFCHR | 0600, makedev(5, 1));
    if (access("/dev/null", F_OK) != 0) (void)mknod("/dev/null", S_IFCHR | 0666, makedev(1, 3));

    mount_if_needed("devtmpfs", "/dev", "devtmpfs", 0, "mode=0755");
    mount_if_needed("proc", "/proc", "proc", 0, NULL);
    mount_if_needed("sysfs", "/sys", "sysfs", 0, NULL);
    mount_if_needed("tmpfs", "/data", "tmpfs", 0, "mode=0771");
    mount_if_needed("tmpfs", "/cache", "tmpfs", 0, "mode=0770");
    mount_if_needed("tmpfs", "/mnt/sdcard", "tmpfs", 0, "mode=0775");
    const char *data_dirs[] = {
        "/data/dalvik-cache", "/data/misc", "/data/system", "/data/local",
        "/data/local/tmp", "/data/app", "/data/tombstones", "/data/property",
        "/cache/dalvik-cache", "/cache/recovery",
    };
    for (size_t i = 0; i < sizeof(data_dirs) / sizeof(data_dirs[0]); i++)
        mkdir_p(data_dirs[i], 0771);
    (void)chmod("/data/dalvik-cache", 0771);
    (void)chmod("/cache/dalvik-cache", 0771);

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
    (void)chmod("/dev/fb0", 0666);
    (void)chmod("/dev/graphics/fb0", 0666);
    mkdir_p("/dev/log", 0777);
    (void)chmod("/dev/kmsg", 0666);
    (void)symlink("/dev/kmsg", "/dev/log/main");
    (void)symlink("/dev/kmsg", "/dev/log/system");
    (void)symlink("/dev/kmsg", "/dev/log/radio");
    (void)symlink("/dev/kmsg", "/dev/log/events");
    make_misc_node("ashmem", 0666);
    make_misc_node("binder", 0666);
    make_misc_node("hwbinder", 0666);
    make_misc_node("vndbinder", 0666);
    make_misc_node("ion", 0666);
    (void)symlink("/dev/fb0", "/dev/graphics/fb0");
    (void)symlink("/dev/fb0", "/dev/graphics/fb1");
    if (access("/dev/binder", F_OK) != 0) {
        (void)mknod("/dev/binder", S_IFCHR | 0666, makedev(10, 59));
        klog("aemu-init: binder fallback 10:59\n");
    }

    if (access("/dev/fb0", F_OK) == 0) {
        klog("aemu-init: stage=fb0-present\n");
    } else {
        klog("aemu-init: stage=fb0-missing\n");
    }
    setenv("PATH", "/sbin:/system/sbin:/system/bin:/system/xbin", 1);
    setenv("LD_LIBRARY_PATH", "/vendor/lib:/system/lib", 1);
    setenv("ANDROID_ROOT", "/system", 1);
    setenv("ANDROID_DATA", "/data", 1);
    { int fd = open("/proc/sys/debug/exception-trace", O_WRONLY); if (fd >= 0) { (void)write(fd, "1", 1); close(fd); } }
    if (access("/debug-service", F_OK) == 0) {
        char target[256] = {0};
        FILE *f = fopen("/debug-service", "r");
        if (f) { if (!fgets(target, sizeof(target), f)) target[0] = 0; fclose(f); }
        char *nl = strchr(target, '\n'); if (nl) *nl = 0;
        if (target[0]) {
            char *argv[8] = {0}; int argc2 = 0;
            char *save = NULL;
            for (char *tok = strtok_r(target, "|", &save); tok && argc2 < 7; tok = strtok_r(NULL, "|", &save))
                argv[argc2++] = tok;
            klog("aemu-init: debug-service %s\n", argv[0]);
            pid_t pid = fork();
            if (pid == 0) { execv(argv[0], argv); _exit(127); }
            int status = 0; waitpid(pid, &status, 0);
            klog("aemu-init: debug-service exit=%d signal=%d\n", WIFEXITED(status) ? WEXITSTATUS(status) : -1, WIFSIGNALED(status) ? WTERMSIG(status) : 0);
        }
    }
    const char *android_init = access("/init-android", X_OK) == 0 ? "/init-android" :
        (access("/system/bin/init", X_OK) == 0 ? "/system/bin/init" : NULL);
    const char *probe = access("/system/bin/aemu-probe", X_OK) == 0 ? "/system/bin/aemu-probe" :
        (access("/system/bin/fb_test", X_OK) == 0 ? "/system/bin/fb_test" : NULL);
    if (android_init == NULL && probe == NULL) {
        klog("aemu-init: stage=failed reason=no-userspace-init\n");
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
    const char *target = android_init ? android_init : probe;
    klog("aemu-init: stage=exec-userspace target=%s\n", target);
    char *args[] = {"/init", NULL};
    execv(target, args);
    klog("aemu-init: stage=failed reason=exec-userspace errno=%d (%s)\n", errno, strerror(errno));
    for (;;) sleep(3600);
}
