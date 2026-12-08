#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <linux/fb.h>
#include <stdint.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <asm/ptrace.h>
#include <dirent.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int logfd = -1;

static void run_evidence_shell(const char *label, const char *command);

static void console_write(const char *text) {
    int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_CLOEXEC);
    if (fd < 0) fd = STDOUT_FILENO;
    if (fd >= 0) {
        (void)write(fd, text, strlen(text));
        if (fd != STDOUT_FILENO) close(fd);
    }
}

static void boot_marker(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n < 0) return;
    console_write(buf);
    if (logfd >= 0) {
        char kmsg[1100];
        int k = snprintf(kmsg, sizeof(kmsg), "<6>%s", buf);
        if (k > 0) (void)write(logfd, kmsg, (size_t)k);
    }
}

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
        int rc = mknod(dev, S_IFCHR | mode, makedev(major_no, minor_no));
        int err = errno;
        (void)chmod(dev, mode);
        klog("aemu-init: misc node %s=%u:%u mknod=%d errno=%d exists=%d\n",
             name, major_no, minor_no, rc, err, access(dev, F_OK) == 0);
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

static int read_uptime(void) {
    FILE *f = fopen("/proc/uptime", "r");
    if (!f) return 0;
    double uptime = 0;
    if (fscanf(f, "%lf", &uptime) != 1) uptime = 0;
    fclose(f);
    return (int)uptime;
}

static int process_count(void) {
    DIR *dir = opendir("/proc");
    if (!dir) return 0;
    int count = 0;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] >= '0' && entry->d_name[0] <= '9') count++;
    }
    closedir(dir);
    return count;
}

static int process_named(const char *name) {
    DIR *dir = opendir("/proc");
    if (!dir) return 0;
    struct dirent *entry;
    int found = 0;
    while (!found && (entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] < '0' || entry->d_name[0] > '9') continue;
        char path[128], comm[64] = {0};
        snprintf(path, sizeof(path), "/proc/%s/comm", entry->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (fgets(comm, sizeof(comm), f)) {
            char *nl = strchr(comm, '\n');
            if (nl) *nl = 0;
            found = strcmp(comm, name) == 0;
        }
        fclose(f);
    }
    closedir(dir);
    return found;
}

static int process_zygote(void) {
    return process_named("zygote") || process_named("app_process");
}


static void raise_printk(void) {
    int fd = open("/proc/sys/kernel/printk", O_WRONLY | O_CLOEXEC);
    if (fd < 0) return;
    char current[64] = {0};
    int rfd = open("/proc/sys/kernel/printk", O_RDONLY | O_CLOEXEC);
    if (rfd >= 0) {
        ssize_t n = read(rfd, current, sizeof(current) - 1);
        close(rfd);
        if (n > 0 && current[0] == '8') { close(fd); return; }
    }
    (void)write(fd, "8", 1);
    close(fd);
}

static int cmdline_has(const char *token) {
    FILE *f = fopen("/proc/cmdline", "r");
    if (!f) return 0;
    char line[2048] = {0};
    size_t n = fread(line, 1, sizeof(line) - 1, f);
    fclose(f);
    if (n == 0) return 0;
    return strstr(line, token) != NULL;
}

static void write_proc_value(const char *path, const char *value) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return;
    ssize_t n = write(fd, value, strlen(value));
    if (n < 0)
        klog("aemu-init: sysctl %s=%s failed: %s\n", path, value, strerror(errno));
    close(fd);
}

static void apply_boot_sysctls(void) {
    // Old prelinked Android libs and linker are happier with a stable low
    // address space. These values are generic, not ROM-specific.
    if (cmdline_has("norandmaps") || cmdline_has("aemu.noaslr=1"))
        write_proc_value("/proc/sys/kernel/randomize_va_space", "0");
    write_proc_value("/proc/sys/vm/mmap_min_addr", "4096");
    write_proc_value("/proc/sys/vm/overcommit_memory", "1");
    write_proc_value("/proc/sys/vm/max_map_count", "65530");

    // ARM32 kernels expose these under /proc/sys/abi when the matching
    // emulation is compiled in. They are harmless when absent.
    if (cmdline_has("aemu.legacy_abi=1")) {
        write_proc_value("/proc/sys/abi/swp", "2");
        write_proc_value("/proc/sys/abi/cp15_barrier", "2");
        write_proc_value("/proc/sys/abi/setend", "2");
    }
}

static void log_cpu_evidence(void) {
    FILE *f = fopen("/proc/cpuinfo", "r");
    if (!f) return;
    char line[512];
    int printed = 0;
    while (fgets(line, sizeof(line), f) && printed < 40) {
        if (strncmp(line, "processor", 9) == 0 || strncmp(line, "model name", 10) == 0
            || strncmp(line, "Features", 8) == 0 || strncmp(line, "CPU architecture", 16) == 0
            || strncmp(line, "CPU part", 8) == 0 || strncmp(line, "Hardware", 8) == 0) {
            klog("aemu-cpu: %s", line);
            printed++;
        }
    }
    fclose(f);
}

static void print_elf_header(const char *path) {
    unsigned char h[52];
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        klog("aemu-elf: %s: open failed: %s\n", path, strerror(errno));
        return;
    }
    ssize_t n = read(fd, h, sizeof(h));
    close(fd);
    if (n < 20 || h[0] != 0x7f || h[1] != 'E' || h[2] != 'L' || h[3] != 'F') {
        klog("aemu-elf: %s: not ELF or too short\n", path);
        return;
    }
    unsigned machine = (unsigned)h[18] | ((unsigned)h[19] << 8);
    unsigned flags = 0;
    if (n >= 40) flags = (unsigned)h[36] | ((unsigned)h[37] << 8) | ((unsigned)h[38] << 16) | ((unsigned)h[39] << 24);
    klog("aemu-elf: %s class=%s machine=%u eabi=%u\n", path,
         h[4] == 2 ? "ELF64" : "ELF32", machine, flags >> 24);
}

static void run_debug_boot_evidence(void) {
    boot_marker("AEMU: debug boot evidence start\n");
    log_cpu_evidence();
    const char *commands[] = {
        "cat /proc/cmdline",
        "ls -l /system/bin/linker /system/lib/libc.so /system/lib/libm.so /system/lib/libstdc++.so /system/lib/liblog.so /system/lib/libdl.so",
        "cat /proc/sys/abi/swp /proc/sys/abi/cp15_barrier /proc/sys/abi/setend 2>/dev/null",
        "cat /proc/sys/vm/mmap_min_addr /proc/sys/kernel/randomize_va_space /proc/sys/vm/overcommit_memory /proc/sys/vm/max_map_count",
        "ls -l /dev/__properties__ /dev/ashmem /dev/binder /dev/graphics/fb0",
        "getprop | head -60",
        "dmesg | tail -150",
        "command -v strace || true",
        "/system/bin/servicemanager & p=$!; sleep 2; kill -0 $p && echo AEMU_DEBUG_SM_ALIVE=1 || echo AEMU_DEBUG_SM_ALIVE=0; kill $p 2>/dev/null",
        "strace -f -tt -s 200 /system/bin/servicemanager 2>&1 | head -120",
        "command -v readelf && readelf -h -A /system/bin/servicemanager 2>&1 | head -120 || echo no-readelf",
        NULL
    };
    for (size_t i = 0; commands[i] != NULL; i++) {
        char label[64];
        snprintf(label, sizeof(label), "debug-%zu", i + 1);
        run_evidence_shell(label, commands[i]);
    }
    print_elf_header("/system/bin/servicemanager");
    print_elf_header("/system/bin/linker");
    print_elf_header("/system/lib/libc.so");
    boot_marker("AEMU: debug boot evidence end\n");
}

static void spawn_to_console(const char *path, char *const argv[]) {
    pid_t pid = fork();
    if (pid != 0) return;
    int fd = open("/dev/console", O_WRONLY | O_NOCTTY);
    if (fd >= 0) {
        (void)dup2(fd, STDOUT_FILENO);
        (void)dup2(fd, STDERR_FILENO);
        if (fd > STDERR_FILENO) close(fd);
    }
    execv(path, argv);
    _exit(127);
}

static void ensure_fifo(const char *path) {
    struct stat st;
    if (lstat(path, &st) == 0 && S_ISFIFO(st.st_mode)) return;
    (void)unlink(path);
    (void)mkfifo(path, 0666);
    (void)chmod(path, 0666);
}

static void mount_persistent(const char *dev, const char *mnt) {
    if (access(dev, F_OK) != 0) return;
    int r = mount(dev, mnt, "ext4", MS_NOATIME, NULL);
    if (r != 0 && errno != EBUSY)
        boot_marker("AEMU: mount %s -> %s failed errno=%d\n", dev, mnt, errno);
}

static void check_binder(void) {
    int fd = open("/dev/binder", O_RDWR | O_CLOEXEC);
    klog("aemu-binder: open fd=%d errno=%d\n", fd, errno);
    if (fd < 0) return;
    void *p = mmap(NULL, 128 * 1024, PROT_READ, MAP_PRIVATE, fd, 0);
    klog("aemu-binder: mmap=%p errno=%d\n", p, errno);
    int version = 0;
    int rc = ioctl(fd, _IOWR('b', 9, int), &version);
    klog("aemu-binder: version ioctl=%d errno=%d version=%d\n", rc, errno, version);
    close(fd);

}

static void ensure_binder_nodes(void) {
    if (access("/dev/ashmem", F_OK) != 0)
        (void)mknod("/dev/ashmem", S_IFCHR | 0666, makedev(10, 61));
    (void)chmod("/dev/ashmem", 0666);
    if (access("/dev/binder", F_OK) != 0)
        (void)mknod("/dev/binder", S_IFCHR | 0666, makedev(10, 60));
    if (access("/dev/hwbinder", F_OK) != 0)
        (void)mknod("/dev/hwbinder", S_IFCHR | 0666, makedev(10, 59));
    if (access("/dev/vndbinder", F_OK) != 0)
        (void)mknod("/dev/vndbinder", S_IFCHR | 0666, makedev(10, 58));
    (void)chmod("/dev/binder", 0666);
    (void)chmod("/dev/hwbinder", 0666);
    (void)chmod("/dev/vndbinder", 0666);
}


static void ensure_block_nodes(void) {
    DIR *dir = opendir("/sys/block");
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strncmp(entry->d_name, "vd", 2) != 0) continue;
        char sys[128], dev[80];
        snprintf(sys, sizeof(sys), "/sys/block/%s/dev", entry->d_name);
        FILE *f = fopen(sys, "r");
        if (!f) continue;
        unsigned major_no = 0, minor_no = 0;
        int ok = fscanf(f, "%u:%u", &major_no, &minor_no) == 2;
        fclose(f);
        if (!ok) continue;
        snprintf(dev, sizeof(dev), "/dev/%s", entry->d_name);
        if (access(dev, F_OK) != 0) {
            (void)mknod(dev, S_IFBLK | 0600, makedev(major_no, minor_no));
        }
        (void)chmod(dev, 0600);
    }
    closedir(dir);
}


static void ensure_input_nodes(void) {
    mkdir_p("/dev/input", 0755);
    DIR *dir = opendir("/sys/class/input");
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strncmp(entry->d_name, "event", 5) != 0) continue;
        char sys[160], dev[96];
        snprintf(sys, sizeof(sys), "/sys/class/input/%s/dev", entry->d_name);
        FILE *f = fopen(sys, "r");
        if (!f) continue;
        unsigned major_no = 0, minor_no = 0;
        int ok = fscanf(f, "%u:%u", &major_no, &minor_no) == 2;
        fclose(f);
        if (!ok) continue;
        snprintf(dev, sizeof(dev), "/dev/input/%s", entry->d_name);
        if (access(dev, F_OK) != 0) {
            (void)mknod(dev, S_IFCHR | 0600, makedev(major_no, minor_no));
        }
        (void)chmod(dev, 0600);
    }
    closedir(dir);
}



static int copy_file(const char *source, const char *target) {
    int in = open(source, O_RDONLY | O_CLOEXEC);
    if (in < 0) return -1;
    int out = open(target, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0755);
    if (out < 0) { close(in); return -1; }
    char buf[8192];
    ssize_t n;
    while ((n = read(in, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w <= 0) { close(in); close(out); return -1; }
            off += w;
        }
    }
    close(in);
    close(out);
    return n < 0 ? -1 : 0;
}


static void reset_dalvik_cache_if_requested(void) {
    if (!cmdline_has("aemu.dalvik.regen=1")) return;
    const char *paths[] = {"/data/dalvik-cache", "/cache/dalvik-cache"};
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        char backup[160];
        snprintf(backup, sizeof(backup), "%s.aemu-regen-%d", paths[i], read_uptime());
        if (rename(paths[i], backup) == 0) {
            klog("aemu-init: dalvik-cache regen moved %s -> %s\n", paths[i], backup);
        } else if (errno != ENOENT) {
            klog("aemu-init: dalvik-cache regen rename %s failed: %s\n", paths[i], strerror(errno));
        }
        mkdir_p(paths[i], 0771);
        (void)chown(paths[i], 1000, 1000);
        (void)chmod(paths[i], 0771);
    }
}

static void skip_surfaceflinger_barrier_wait(void) {
    const char *source = "/system/lib/libsurfaceflinger.so";
    int in = open(source, O_RDONLY | O_CLOEXEC);
    if (in < 0) return;
    struct stat st;
    if (fstat(in, &st) != 0 || st.st_size < 4096 || st.st_size > (32 * 1024 * 1024)) {
        close(in);
        return;
    }
    size_t size = (size_t)st.st_size;
    unsigned char *buf = malloc(size);
    if (!buf) { close(in); return; }
    size_t got = 0;
    while (got < size) {
        ssize_t n = read(in, buf + got, size - got);
        if (n <= 0) break;
        got += (size_t)n;
    }
    close(in);
    if (got != size) { free(buf); return; }

    /* SurfaceFlinger::onFirstRef(): run() then mReadyToRunBarrier.wait().
     * Older AOSP releases never wake this futex under TCG, so publish()
     * never reaches servicemanager. NOP the wait; newer releases publish
     * before the barrier anyway. */
    static const unsigned char sig[6] = {0xb1, 0x20, 0x83, 0x00, 0xe8, 0x18};
    size_t hits = 0, hit = 0;
    for (size_t i = 0; i + sizeof(sig) + 4 <= size; i++) {
        if (memcmp(buf + i, sig, sizeof(sig)) == 0) { hits++; hit = i; }
    }
    if (hits != 1) { free(buf); return; }
    unsigned char *bl = buf + hit + sizeof(sig);
    if ((bl[0] & 0xf8) != 0xf0 || (bl[1] & 0xc0) != 0xc0) { free(buf); return; }
    bl[0] = 0x00; bl[1] = 0xbf; bl[2] = 0x00; bl[3] = 0xbf;

    mkdir_p("/tmp/lib", 0755);
    int out = open("/tmp/lib/libsurfaceflinger.so", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out >= 0) {
        size_t off = 0;
        while (off < size) {
            ssize_t n = write(out, buf + off, size - off);
            if (n <= 0) break;
            off += (size_t)n;
        }
        close(out);
        if (off == size && mount("/tmp/lib/libsurfaceflinger.so", source, NULL, MS_BIND, NULL) == 0)
            klog("aemu-sf: skipped onFirstRef barrier wait\n");
    }
    free(buf);
}

static void install_virtual_hal_overlay(void) {
    char fbname[64] = {0};
    FILE *f = fopen("/sys/class/graphics/fb0/name", "r");
    if (!f) return;
    if (fgets(fbname, sizeof(fbname), f)) {
        char *nl = strchr(fbname, '\n'); if (nl) *nl = 0;
    }
    fclose(f);
    if (!strstr(fbname, "virtio") && !strstr(fbname, "drm")) return;
    if (access("/system/lib/hw/gralloc.default.so", R_OK) != 0) return;

    mkdir_p("/mnt/hw-orig", 0755);
    mkdir_p("/tmp/hw", 0755);
    if (mount("/system/lib/hw", "/mnt/hw-orig", NULL, MS_BIND, NULL) != 0) {
        klog("aemu-hal: bind original failed: %s\n", strerror(errno));
        return;
    }
    if (mount("tmpfs", "/tmp/hw", "tmpfs", 0, "mode=0755") != 0) {
        klog("aemu-hal: tmpfs failed: %s\n", strerror(errno));
        return;
    }
    DIR *dir = opendir("/mnt/hw-orig");
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] == '.') continue;
        char source[192], target[192];
        snprintf(source, sizeof(source), "/mnt/hw-orig/%s", entry->d_name);
        snprintf(target, sizeof(target), "/tmp/hw/%s", entry->d_name);
        (void)symlink(source, target);
    }
    closedir(dir);

    char hardware[64] = {0};
    FILE *cmdline = fopen("/proc/cmdline", "r");
    if (cmdline) {
        char line[1024];
        if (fgets(line, sizeof(line), cmdline)) {
            char *p = strstr(line, "androidboot.hardware=");
            if (p) {
                p += strlen("androidboot.hardware=");
                size_t n = 0;
                while (p[n] && p[n] != ' ' && p[n] != '\n' && n + 1 < sizeof(hardware)) {
                    hardware[n] = p[n]; n++;
                }
                hardware[n] = 0;
            }
        }
        fclose(cmdline);
    }
    const char *variants[] = {hardware, "default", "goldfish", "qsd8k", "msm7x30", ""};
    for (size_t i = 0; i < sizeof(variants) / sizeof(variants[0]); i++) {
        if (i > 0 && variants[i][0] && strcmp(variants[i], hardware) == 0) continue;
        char variant[192];
        if (variants[i][0])
            snprintf(variant, sizeof(variant), "/tmp/hw/gralloc.%s.so", variants[i]);
        else
            snprintf(variant, sizeof(variant), "/tmp/hw/gralloc..so");
        (void)unlink(variant);
        if (copy_file("/mnt/hw-orig/gralloc.default.so", variant) == 0)
            klog("aemu-hal: gralloc %s -> default\n", variants[i][0] ? variants[i] : "(empty)");
        else
            klog("aemu-hal: gralloc copy %s failed: %s\n", variant, strerror(errno));
    }
    if (mount("/tmp/hw", "/system/lib/hw", NULL, MS_BIND, NULL) != 0)
        klog("aemu-hal: overlay bind failed: %s\n", strerror(errno));
    else
        klog("aemu-hal: overlay active for %s\n", hardware[0] ? hardware : "(empty)");
}

static void ensure_std_fds(void) {
    for (int fd = 0; fd <= 2; fd++) {
        if (fcntl(fd, F_GETFD) >= 0) continue;
        int n = open("/dev/null", O_RDWR);
        if (n < 0) continue;
        if (n != fd) {
            (void)dup2(n, fd);
            (void)close(n);
        }
    }
}

static void ensure_dev_aliases(void) {
    ensure_std_fds();
    ensure_binder_nodes();
    ensure_block_nodes();
    ensure_input_nodes();
    if (access("/dev/console", F_OK) != 0)
        (void)mknod("/dev/console", S_IFCHR | 0600, makedev(5, 1));
    if (access("/dev/null", F_OK) != 0)
        (void)mknod("/dev/null", S_IFCHR | 0666, makedev(1, 3));
    if (access("/dev/urandom", F_OK) != 0)
        (void)mknod("/dev/urandom", S_IFCHR | 0666, makedev(1, 9));
    if (access("/dev/random", F_OK) != 0)
        (void)mknod("/dev/random", S_IFCHR | 0666, makedev(1, 8));
    if (access("/dev/zero", F_OK) != 0)
        (void)mknod("/dev/zero", S_IFCHR | 0666, makedev(1, 5));
    (void)chmod("/dev/urandom", 0666);
    (void)chmod("/dev/random", 0666);
    (void)chmod("/dev/zero", 0666);
    mkdir_p("/data", 0755);
    mkdir_p("/cache", 0755);
    mount_persistent("/dev/vdb", "/data");
    mount_persistent("/dev/vdc", "/cache");
    /* Devices without a formatted cache partition still need a persistent
     * dexopt cache, otherwise every boot re-optimizes framework jars. */
    mkdir_p("/data/cache", 0771);
    if (mount("/data/cache", "/cache", NULL, MS_BIND, NULL) != 0 && errno != EBUSY)
        boot_marker("AEMU: cache fallback bind failed errno=%d\n", errno);
    mkdir_p("/dev/log", 0777);
    ensure_fifo("/dev/log/main");
    ensure_fifo("/dev/log/system");
    ensure_fifo("/dev/log/radio");
    ensure_fifo("/dev/log/events");
    if (access("/dev/fb0", F_OK) != 0) {
        (void)mknod("/dev/fb0", S_IFCHR | 0666, makedev(29, 0));
        (void)chmod("/dev/fb0", 0666);
    }
    if (access("/dev/tty0", F_OK) != 0) {
        (void)mknod("/dev/tty0", S_IFCHR | 0666, makedev(4, 0));
        (void)chmod("/dev/tty0", 0666);
    }
    mkdir_p("/dev/graphics", 0755);
    if (access("/dev/graphics/fb0", F_OK) != 0)
        (void)symlink("/dev/fb0", "/dev/graphics/fb0");
    mkdir_p("/cache/dalvik-cache", 0771);
    (void)chown("/cache/dalvik-cache", 1000, 1000);
    mkdir_p("/data/misc/keystore", 0777);
    (void)chown("/data/misc/keystore", 1017, 1017);
    (void)chmod("/data/misc/keystore", 0777);
    mkdir_p("/cache/dalvik-cache", 0771);
    (void)chown("/cache/dalvik-cache", 1000, 1000);
    mkdir_p("/data/dalvik-cache", 0771);
    (void)chown("/data/dalvik-cache", 1000, 1000);
    /* /data is a persistent ext2 image now, so dexopt output stays here. */
    mkdir_p("/data/system", 0770);
    (void)chown("/data/system", 1000, 1000);
    mkdir_p("/data/app", 0771);
    (void)chown("/data/app", 1000, 1000);
    mkdir_p("/data/data", 0771);
    (void)chown("/data/data", 1000, 1000);
    mkdir_p("/data/local/tmp", 0771);
    (void)chown("/data/local/tmp", 2000, 2000);
    mkdir_p("/data/property", 0700);
    mkdir_p("/data/misc", 0771);
    mkdir_p("/data/tombstones", 0771);
}

static void run_evidence_shell(const char *label, const char *command) {
    pid_t pid = fork();
    if (pid != 0) {
        if (pid < 0) return;
        /* A dumpsys or logcat call can block forever when a guest binder
         * service is dead. Evidence must never stall the boot loop. */
        for (int waited = 0; waited < 200; waited++) {
            int status = 0;
            pid_t done = waitpid(pid, &status, WNOHANG);
            if (done == pid) return;
            if (done < 0 && errno != EINTR) return;
            usleep(100000);
        }
        klog("aemu-evidence: %s timed out; killing pid %d\n", label, pid);
        (void)kill(-pid, SIGKILL);
        (void)kill(pid, SIGKILL);
        (void)waitpid(pid, NULL, 0);
        return;
    }
    (void)setpgid(0, 0);
    int fd = open("/dev/console", O_WRONLY | O_NOCTTY);
    if (fd >= 0) {
        (void)dup2(fd, STDOUT_FILENO);
        (void)dup2(fd, STDERR_FILENO);
        if (fd > STDERR_FILENO) close(fd);
    }
    dprintf(STDOUT_FILENO, "aemu-evidence: %s\n", label);
    setenv("PATH", "/system/bin:/sbin:/bin:/usr/bin", 1);
    setenv("BOOTCLASSPATH",
           "/system/framework/core.jar:/system/framework/bouncycastle.jar:"
           "/system/framework/ext.jar:/system/framework/framework.jar:"
           "/system/framework/android.policy.jar:/system/framework/services.jar:"
           "/system/framework/core-junit.jar", 1);
    execl("/system/bin/sh", "sh", "-c", command, (char *)NULL);
    dprintf(STDOUT_FILENO, "aemu-evidence: %s: /system/bin/sh unavailable errno=%d\n", label, errno);
    _exit(127);
}


#define AEMU_FB_MAGIC "AEMUFB1"
#define AEMU_FB_HEADER_SIZE 4096
#define AEMU_FB_SLOT_SIZE (4u * 1024u * 1024u)
#define AEMU_FB_SLOTS 8

struct aemu_fb_header {
    char magic[8];
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t bpp;
    uint32_t bytes;
    uint32_t red_offset;
    uint32_t green_offset;
    uint32_t blue_offset;
    uint32_t transp_offset;
    uint32_t timestamp;
    uint32_t slot;
    uint32_t flags;
} __attribute__((packed));

static void log_fb_sysfs(const char *name) {
    char path[160], value[512];
    snprintf(path, sizeof(path), "/sys/class/graphics/fb0/%s", name);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        klog("AEMU_FB_SYSFS %s=<missing>\n", name);
        return;
    }
    ssize_t n = read(fd, value, sizeof(value) - 1);
    close(fd);
    if (n < 0) n = 0;
    value[n] = 0;
    for (ssize_t i = 0; i < n; i++) if (value[i] == '\n' || value[i] == '\r') value[i] = ' ';
    klog("AEMU_FB_SYSFS %s=%s\n", name, value);
}

static const char *framebuffer_path(void) {
    if (access("/dev/graphics/fb0", R_OK) == 0) return "/dev/graphics/fb0";
    if (access("/dev/fb0", R_OK) == 0) return "/dev/fb0";
    return NULL;
}

static const char *evidence_block_device(void) {
    static char best[64];
    DIR *dir = opendir("/sys/block");
    if (!dir) return NULL;
    best[0] = 0;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strncmp(entry->d_name, "vd", 2) != 0 || strlen(entry->d_name) > 8) continue;
        if (best[0] == 0 || strcmp(entry->d_name, best) > 0) {
            snprintf(best, sizeof(best), "%s", entry->d_name);
        }
    }
    closedir(dir);
    if (!best[0]) return NULL;
    static char path[80];
    snprintf(path, sizeof(path), "/dev/%s", best);
    return path;
}

static void fb_pan_tick(void) {
    const char *path = framebuffer_path();
    if (!path) return;
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) return;
    struct fb_var_screeninfo var;
    if (ioctl(fd, FBIOGET_VSCREENINFO, &var) == 0) {
        var.yoffset = 0;
        var.xoffset = 0;
        (void)ioctl(fd, FBIOPAN_DISPLAY, &var);
    }
    close(fd);
}

static void dump_framebuffer_evidence(void) {
    static int last_uptime = -1;
    int uptime = read_uptime();
    if (uptime < 15 || (last_uptime >= 0 && uptime - last_uptime < 10)) return;
    last_uptime = uptime;

    log_fb_sysfs("virtual_size");
    log_fb_sysfs("bits_per_pixel");
    log_fb_sysfs("stride");
    log_fb_sysfs("name");

    const char *path = framebuffer_path();
    if (!path) {
        klog("AEMU_FB_OPEN path=<missing>\n");
        return;
    }
    int fb = open(path, O_RDONLY | O_CLOEXEC);
    if (fb < 0) {
        klog("AEMU_FB_OPEN path=%s errno=%d %s\n", path, errno, strerror(errno));
        return;
    }
    struct fb_var_screeninfo var;
    struct fb_fix_screeninfo fix;
    memset(&var, 0, sizeof(var));
    memset(&fix, 0, sizeof(fix));
    int vi = ioctl(fb, FBIOGET_VSCREENINFO, &var);
    int fi = ioctl(fb, FBIOGET_FSCREENINFO, &fix);
    uint32_t stride = fix.line_length;
    if (stride == 0) stride = var.xres * (var.bits_per_pixel / 8);
    uint32_t bytes = stride * var.yres;
    klog("AEMU_FB_IOCTL path=%s var=%d fix=%d xres=%u yres=%u xres_virtual=%u yres_virtual=%u bpp=%u stride=%u bytes=%u\n",
         path, vi, fi, var.xres, var.yres, var.xres_virtual, var.yres_virtual,
         var.bits_per_pixel, stride, bytes);
    if (bytes == 0 || bytes > AEMU_FB_SLOT_SIZE - AEMU_FB_HEADER_SIZE) {
        klog("AEMU_FB_DUMP skipped bytes=%u limit=%u\n", bytes,
             (unsigned)(AEMU_FB_SLOT_SIZE - AEMU_FB_HEADER_SIZE));
        close(fb);
        return;
    }
    unsigned char *pixels = mmap(NULL, bytes, PROT_READ, MAP_SHARED, fb, 0);
    if (pixels == MAP_FAILED) {
        klog("AEMU_FB_MMAP path=%s bytes=%u errno=%d %s\n",
             path, bytes, errno, strerror(errno));
        close(fb);
        return;
    }
    close(fb);

    const char *device = evidence_block_device();
    if (!device) {
        klog("AEMU_FB_DUMP skipped no-vd-device\n");
        free(pixels);
        return;
    }
    int out = open(device, O_WRONLY | O_SYNC | O_CLOEXEC);
    if (out < 0) {
        klog("AEMU_FB_DUMP skipped device=%s errno=%d %s\n", device, errno, strerror(errno));
        free(pixels);
        return;
    }
    uint32_t slot = (uint32_t)((uptime / 15) % AEMU_FB_SLOTS);
    off_t base = (off_t)slot * AEMU_FB_SLOT_SIZE;
    struct aemu_fb_header header;
    memset(&header, 0, sizeof(header));
    memcpy(header.magic, AEMU_FB_MAGIC, 8);
    header.version = 1;
    header.width = var.xres;
    header.height = var.yres;
    header.stride = stride;
    header.bpp = var.bits_per_pixel;
    header.bytes = bytes;
    header.red_offset = var.red.offset;
    header.green_offset = var.green.offset;
    header.blue_offset = var.blue.offset;
    header.transp_offset = var.transp.offset;
    header.timestamp = (uint32_t)time(NULL);
    header.slot = slot;
    ssize_t hw = pwrite(out, &header, sizeof(header), base);
    ssize_t pw = pwrite(out, pixels, bytes, base + AEMU_FB_HEADER_SIZE);
    close(out);
    klog("AEMU_FB_DUMP device=%s slot=%u header=%zd pixels=%zd bytes=%u uptime=%d\n",
         device, slot, hw, pw, bytes, uptime);
    munmap(pixels, bytes);
}

static void run_fb_evidence_shell(void) {
    static int last_uptime = -1;
    int uptime = read_uptime();
    if (uptime < 15 || (last_uptime >= 0 && uptime - last_uptime < 15)) return;
    last_uptime = uptime;
    run_evidence_shell("fb-props",
        "getprop init.svc.bootanim; getprop sys.boot_completed; "
        "getprop ro.build.version.sdk; getprop ro.build.version.release; "
        "getprop ro.product.cpu.abi; getprop ro.hardware");
    run_evidence_shell("fb-processes",
        "ps | grep -E 'system_server|bootanimation|surfaceflinger|zygote|servicemanager'");
}

static void run_display_state_evidence(void) {
    static int last_uptime = -1;
    int uptime = read_uptime();
    if (uptime < 40 || (last_uptime >= 0 && uptime - last_uptime < 30)) return;
    last_uptime = uptime;

    /* Keep the display awake and dismiss a keyguard. `settings` is not
     * present on older SDKs, so fall back to the settings provider database
     * and the legacy svc command. All failures are logged, never fatal. */
    run_evidence_shell("display-awake",
        "if command -v settings >/dev/null 2>&1; then "
        "settings put system screen_off_timeout 2147483647; "
        "settings put global stay_on_while_plugged_in 7; "
        "settings put secure stay_on_while_plugged_in 7; "
        "else echo settings-command-absent; fi; "
        "if command -v sqlite3 >/dev/null 2>&1; then "
        "sqlite3 /data/data/com.android.providers.settings/databases/settings.db "
        "\"update system set value='2147483647' where name='screen_off_timeout';"
        "update system set value='7' where name='stay_on_while_plugged_in';\"; "
        "else echo sqlite3-absent; fi; "
        "svc power stayon true 2>&1; "
        "input keyevent 82 2>&1; input keyevent 3 2>&1; "
        "setprop persist.sys.stay_on 1 2>&1; echo awake-done");
    run_evidence_shell("display-power", "dumpsys power 2>&1");
    /* dumpsys SurfaceFlinger crashes SF when DisplayHardware is not ready. */
    // run_evidence_shell("display-surfaceflinger", "dumpsys SurfaceFlinger 2>&1");
    run_evidence_shell("display-window", "dumpsys window 2>&1; dumpsys window policy 2>&1");
    run_evidence_shell("display-activity", "dumpsys activity 2>&1");
    run_evidence_shell("display-props",
        "getprop 2>&1; "
        "cat /sys/class/leds/lcd-backlight/brightness 2>&1; "
        "cat /sys/class/leds/lcd-backlight/max_brightness 2>&1");
    run_evidence_shell("display-logcat",
        "logcat -d -b main -b system -b events -t 300 2>&1");
}
static void probe_software_tls(void) {
#ifdef __arm__
    volatile unsigned *slot = (volatile unsigned *)0xffff0ff0;
    unsigned before = *slot;
    register unsigned r0 asm("r0") = 0x12345678;
    register unsigned r7 asm("r7") = 0x0f0005;
    asm volatile("svc 0" : : "r"(r0), "r"(r7) : "memory");
    unsigned after = *slot;
    klog("aemu-tls: software-slot before=%08x after=%08x", before, after);
    r0 = 0;
    asm volatile("svc 0" : : "r"(r0), "r"(r7) : "memory");
#else
    klog("aemu-tls: not arm");
#endif
}

static void run_zygote_evidence(void) {
    static int last_uptime = -1;
    int uptime = read_uptime();
    if (uptime < 25 || (last_uptime >= 0 && uptime - last_uptime < 30)) return;
    last_uptime = uptime;
    run_evidence_shell("zygote-status",
        "getprop init.svc.zygote; getprop init.svc.app_process; "
        "getprop sys.boot_completed; getprop ro.build.version.sdk; "
        "getprop dalvik.vm.heapsize; getprop dalvik.vm.heapgrowthlimit; "
        "getprop dalvik.vm.execution-mode; getprop ro.build.type; "
        "setprop service.bootanim.exit 1 2>&1; stop bootanim 2>&1; "
        "setprop ctl.stop bootanim 2>&1; echo SF-MAPS; cat /proc/88/maps 2>&1; "
        "echo SERVICE-LIST; service list 2>&1");
    run_evidence_shell("zygote-sockets",
        "ps; cat /proc/net/unix; cat /proc/mounts; cat /proc/meminfo");
    run_evidence_shell("zygote-logcat",
        "logcat -d -b main -b system -b crash -t 300 2>&1");
    run_evidence_shell("zygote-maps",
        "echo zygote=$(pidof zygote) app_process=$(pidof app_process) surfaceflinger=$(pidof surfaceflinger); "
        "cat /proc/$(pidof zygote)/maps");
}

static void run_zygote_strace(void) {
    static int done;
    if (done || read_uptime() < 30) return;
    done = 1;
    run_evidence_shell("zygote-strace",
        "if command -v strace >/dev/null 2>&1; then "
        "timeout 3 strace -f -tt -s 200 -p $(pidof zygote) 2>&1 | tail -200; "
        "else echo strace-unavailable; fi");
}

static void run_surfaceflinger_strace(void) {
    static int done;
    if (done || read_uptime() < 90) return;
    done = 1;
    run_evidence_shell("surfaceflinger-strace",
        "for d in /proc/[0-9]*; do c=$(cat $d/comm 2>/dev/null); "
        "case \"$c\" in surfaceflinger) "
        "/system/xbin/strace -f -tt -s 120 -p ${d##*/} -o /dev/console & ;; esac; done");
}

static void run_boot_evidence(void) {
    static int done;
    if (done) return;
    done = 1;
    run_evidence_shell("system-bin", "ls -l /system/bin | head -40");
    run_evidence_shell("critical-binaries",
                       "ls -l /system/bin/servicemanager /system/bin/installd /system/bin/keystore");
    run_evidence_shell("mount", "mount");
    run_evidence_shell("id", "id");
    run_evidence_shell("proc-mounts", "cat /proc/mounts");
}

static void log_reader(const char *path) {
    int out = open("/dev/console", O_WRONLY | O_CLOEXEC);
    if (out < 0) out = STDOUT_FILENO;
    char line[4096];
    size_t used = 0;
    for (;;) {
        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) { sleep(1); continue; }
        struct stat open_st, path_st;
        (void)fstat(fd, &open_st);
        for (;;) {
            char buf[2048];
            ssize_t n = read(fd, buf, sizeof(buf));
            if (n < 0 && errno == EAGAIN) { usleep(100000); continue; }
            if (n == 0) {
                if (stat(path, &path_st) != 0 || path_st.st_ino != open_st.st_ino ||
                    path_st.st_dev != open_st.st_dev) goto next;
                usleep(100000);
                continue;
            }
            if (n < 0) goto next;
            for (ssize_t i = 0; i < n; i++) {
                unsigned char c = (unsigned char)buf[i];
                if (c >= 32 && c < 127) {
                    if (used + 1 < sizeof(line)) line[used++] = (char)c;
                } else {
                    if (used >= 4) {
                        line[used] = 0;
                        (void)dprintf(out, "LOGR: %s\n", line);
                    }
                    used = 0;
                }
            }
        }
next:
        close(fd);
    }
}

static void start_log_readers(void) {
    static const char *paths[] = {"/dev/log/main", "/dev/log/system", "/dev/log/radio", "/dev/log/events"};
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        pid_t pid = fork();
        if (pid == 0) { log_reader(paths[i]); _exit(0); }
    }
}

static int boot_completed(void) {
    FILE *pipe = popen("/system/bin/getprop sys.boot_completed 2>/dev/null", "r");
    if (!pipe) return 0;
    char value[8] = {0};
    size_t got = fread(value, 1, sizeof(value) - 1, pipe);
    pclose(pipe);
    return got > 0 && value[0] == '1';
}

static void run_sm_probe(void) {
    static int done;
    if (done || read_uptime() < 20) return;
    done = 1;
    pid_t p = fork();
    if (p == 0) {
        int fd = open("/dev/console", O_WRONLY | O_NOCTTY);
        if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        execl("/system/bin/servicemanager", "servicemanager", (char *)NULL);
        _exit(127);
    }
    if (p > 0) {
        sleep(3);
        kill(p, SIGKILL);
        int st = 0;
        (void)waitpid(p, &st, 0);
        klog("aemu-smprobe: done status=0x%x\n", st);
    }
}

static void run_service_list(void) {
    static int last;
    int now = read_uptime();
    if (now - last < 10) return;
    last = now;
    pid_t p = fork();
    if (p == 0) {
        int fd = open("/dev/console", O_WRONLY | O_NOCTTY);
        if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        execl("/system/bin/service", "service", "list", (char *)NULL);
        _exit(127);
    }
    if (p > 0) {
        int st = 0;
        (void)waitpid(p, &st, 0);
        klog("aemu-service: list rc=%d\n", WEXITSTATUS(st));
        p = fork();
        if (p == 0) {
            int fd = open("/dev/console", O_WRONLY | O_NOCTTY);
            if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
            execl("/system/bin/service", "service", "check", "SurfaceFlinger", (char *)NULL);
            _exit(127);
        }
        if (p > 0) { (void)waitpid(p, &st, 0); klog("aemu-service: check rc=%d\n", WEXITSTATUS(st)); }
    }
}


static void log_address_mapping(const char *pid, unsigned long pc, unsigned long lr) {
    char path[128];
    snprintf(path, sizeof(path), "/proc/%s/maps", pid);
    FILE *f = fopen(path, "r");
    if (!f) return;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        unsigned long start = 0, end = 0;
        if (sscanf(line, "%lx-%lx", &start, &end) != 2) continue;
        if ((pc >= start && pc < end) || (lr >= start && lr < end))
            klog("aemu-addr-map: pc=0x%08lx lr=0x%08lx %s", pc, lr, line);
    }
    fclose(f);
}

static void sample_thread_regs(const char *name) {
    DIR *dir = opendir("/proc");
    if (!dir) return;
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char path[128], comm[128] = {0};
        snprintf(path, sizeof(path), "/proc/%s/comm", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (fgets(comm, sizeof(comm), f)) { char *nl = strchr(comm, '\n'); if (nl) *nl = 0; }
        fclose(f);
        if (strcmp(comm, name) != 0) continue;
        char tdir[128];
        snprintf(tdir, sizeof(tdir), "/proc/%s/task", de->d_name);
        DIR *td = opendir(tdir);
        if (!td) continue;
        struct dirent *te;
        while ((te = readdir(td)) != NULL) {
            if (te->d_name[0] < '0' || te->d_name[0] > '9') continue;
            char tcomm[64] = {0};
            snprintf(path, sizeof(path), "/proc/%s/task/%s/comm", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { if (fgets(tcomm, sizeof(tcomm), f)) { char *nl = strchr(tcomm, '\n'); if (nl) *nl = 0; } fclose(f); }
            if (strcmp(tcomm, "SurfaceFlinger") != 0) continue;
            pid_t tid = (pid_t)atoi(te->d_name);
            if (ptrace(PTRACE_ATTACH, tid, NULL, NULL) != 0) {
                klog("aemu-ptrace: attach tid=%d errno=%d\n", tid, errno);
                continue;
            }
            int status = 0;
            (void)waitpid(tid, &status, __WALL);
            struct pt_regs regs;
            memset(&regs, 0, sizeof(regs));
            if (ptrace(PTRACE_GETREGS, tid, NULL, &regs) == 0) {
                klog("aemu-ptrace: tid=%d pc=0x%08lx lr=0x%08lx sp=0x%08lx r0=0x%08lx r1=0x%08lx r2=0x%08lx r3=0x%08lx r7=0x%08lx\n",
                     tid, (unsigned long)regs.ARM_pc, (unsigned long)regs.ARM_lr,
                     (unsigned long)regs.ARM_sp, (unsigned long)regs.ARM_r0, (unsigned long)regs.ARM_r1,
                     (unsigned long)regs.ARM_r2, (unsigned long)regs.ARM_r3, (unsigned long)regs.ARM_r7);
                log_address_mapping(de->d_name, (unsigned long)regs.ARM_pc, (unsigned long)regs.ARM_lr);
                for (int i = 0; i < 12; i++) {
                    errno = 0;
                    long word = ptrace(PTRACE_PEEKDATA, tid, (void *)(regs.ARM_sp + i * 4), NULL);
                    if (errno == 0) klog("aemu-stackword: tid=%d [sp+%d]=0x%08lx\n", tid, i * 4, (unsigned long)word);
                }
            } else {
                klog("aemu-ptrace: getregs tid=%d errno=%d\n", tid, errno);
            }
            (void)ptrace(PTRACE_DETACH, tid, NULL, NULL);
        }
        closedir(td);
    }
    closedir(dir);
}

static void log_proc_state(const char *name) {
    DIR *dir = opendir("/proc");
    if (!dir) return;
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char path[128], comm[128] = {0};
        snprintf(path, sizeof(path), "/proc/%s/comm", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (fgets(comm, sizeof(comm), f)) {
            char *nl = strchr(comm, '\n'); if (nl) *nl = 0;
        }
        fclose(f);
        if (strcmp(comm, name) != 0) continue;
        char wchan[128] = {0};
        snprintf(path, sizeof(path), "/proc/%s/wchan", de->d_name);
        f = fopen(path, "r");
        if (f) { if (fgets(wchan, sizeof(wchan), f)) { char *nl = strchr(wchan, '\n'); if (nl) *nl = 0; } fclose(f); }
        klog("aemu-proc: %s pid=%s wchan=%s\n", name, de->d_name, wchan);
        char tdir[128];
        snprintf(tdir, sizeof(tdir), "/proc/%s/task", de->d_name);
        DIR *td = opendir(tdir);
        if (td) {
            struct dirent *te;
            while ((te = readdir(td)) != NULL) {
                if (te->d_name[0] < '0' || te->d_name[0] > '9') continue;
                char tpath[160], tcomm[64] = {0}, twchan[128] = {0};
                snprintf(tpath, sizeof(tpath), "/proc/%s/task/%s/comm", de->d_name, te->d_name);
                FILE *tf = fopen(tpath, "r");
                if (tf) { if (fgets(tcomm, sizeof(tcomm), tf)) { char *nl = strchr(tcomm, '\n'); if (nl) *nl = 0; } fclose(tf); }
                snprintf(tpath, sizeof(tpath), "/proc/%s/task/%s/wchan", de->d_name, te->d_name);
                tf = fopen(tpath, "r");
                if (tf) { if (fgets(twchan, sizeof(twchan), tf)) { char *nl = strchr(twchan, '\n'); if (nl) *nl = 0; } fclose(tf); }
                klog("aemu-thread: %s tid=%s comm=%s wchan=%s\n", name, te->d_name, tcomm, twchan);
            }
            closedir(td);
        }
        snprintf(path, sizeof(path), "/proc/%s/maps", de->d_name);
        f = fopen(path, "r");
        if (f) {
            static pid_t last_sf_pid = -1;
            int all = cmdline_has("aemu.debug=1") && strcmp(name, "surfaceflinger") == 0 && atoi(de->d_name) != last_sf_pid;
            if (all) last_sf_pid = atoi(de->d_name);
            char line[256];
            while (fgets(line, sizeof(line), f)) {
                if (all)
                    klog("aemu-allmap: %s", line);
                else if (strstr(line, "libEGL") || strstr(line, "libGLES") || strstr(line, "gralloc") || strstr(line, "libbinder") || strstr(line, "libc.so"))
                    klog("aemu-map: %s", line);
            }
            fclose(f);
        }
        snprintf(path, sizeof(path), "/proc/%s/stack", de->d_name);
        f = fopen(path, "r");
        if (f) {
            char line[160];
            while (fgets(line, sizeof(line), f)) klog("aemu-stack: %s", line);
            fclose(f);
        }
    }
    closedir(dir);
}

static void log_thread_pc(const char *name) {
    static int last_zygote, last_surfaceflinger, last_system_server;
    int *last = &last_zygote;
    if (strcmp(name, "surfaceflinger") == 0) last = &last_surfaceflinger;
    else if (strcmp(name, "system_server") == 0) last = &last_system_server;
    int uptime = read_uptime();
    if (uptime - *last < 15) return;
    *last = uptime;
    DIR *dir = opendir("/proc");
    if (!dir) return;
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char path[160], comm[64] = {0};
        snprintf(path, sizeof(path), "/proc/%s/comm", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (fgets(comm, sizeof(comm), f)) { char *nl = strchr(comm, '\n'); if (nl) *nl = 0; }
        fclose(f);
        if (strcmp(comm, name) != 0) continue;
        snprintf(path, sizeof(path), "/proc/%s/task", de->d_name);
        DIR *td = opendir(path);
        if (!td) continue;
        struct dirent *te;
        while ((te = readdir(td)) != NULL) {
            if (te->d_name[0] < '0' || te->d_name[0] > '9') continue;
            char tcomm[64] = {0}, stat[512] = {0}, syscall[256] = {0}, wchan[128] = {0};
            snprintf(path, sizeof(path), "/proc/%s/task/%s/comm", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { if (fgets(tcomm, sizeof(tcomm), f)) { char *nl = strchr(tcomm, '\n'); if (nl) *nl = 0; } fclose(f); }
            snprintf(path, sizeof(path), "/proc/%s/task/%s/stat", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { (void)fgets(stat, sizeof(stat), f); fclose(f); }
            snprintf(path, sizeof(path), "/proc/%s/task/%s/syscall", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { (void)fgets(syscall, sizeof(syscall), f); fclose(f); }
            snprintf(path, sizeof(path), "/proc/%s/task/%s/wchan", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { (void)fgets(wchan, sizeof(wchan), f); fclose(f); }
            char state = '?'; unsigned long utime = 0, stime = 0;
            char *rp = strrchr(stat, ')');
            if (rp) sscanf(rp + 2, "%c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %lu %lu",
                           &state, &utime, &stime);
            klog("aemu-thread-pc: comm=%s tid=%s state=%c utime=%lu stime=%lu stat=%s syscall=%s wchan=%s\n",
                 tcomm, te->d_name, state, utime, stime, stat, syscall, wchan);
        }
        closedir(td);
    }
    closedir(dir);
}

static void log_unix_socket_for(const char *label, const char *target) {
    const char *open = strstr(target, "socket:[");
    if (!open) return;
    char inode[32];
    snprintf(inode, sizeof(inode), "%s", open + 8);
    char *close = strchr(inode, ']');
    if (close) *close = 0;
    FILE *f = fopen("/proc/net/unix", "r");
    if (!f) return;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        if (strstr(line, inode)) klog("aemu-%s-socket: %s", label, line);
    }
    fclose(f);
}

static void log_socket_peers(const char *label, const char *inode) {
    DIR *dir = opendir("/proc");
    if (!dir) return;
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char comm[64] = {0}, path[192], target[256];
        snprintf(path, sizeof(path), "/proc/%s/comm", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (fgets(comm, sizeof(comm), f)) { char *nl = strchr(comm, '\n'); if (nl) *nl = 0; }
        fclose(f);
        snprintf(path, sizeof(path), "/proc/%s/fd", de->d_name);
        DIR *fd = opendir(path);
        if (!fd) continue;
        struct dirent *fe;
        while ((fe = readdir(fd)) != NULL) {
            if (fe->d_name[0] == '.') continue;
            snprintf(path, sizeof(path), "/proc/%s/fd/%s", de->d_name, fe->d_name);
            ssize_t n = readlink(path, target, sizeof(target) - 1);
            if (n <= 0) continue;
            target[n] = 0;
            if (strstr(target, inode))
                klog("aemu-%s-peer: pid=%s comm=%s fd=%s -> %s\n",
                     label, de->d_name, comm, fe->d_name, target);
        }
        closedir(fd);
    }
    closedir(dir);
}

static void dump_task_syscalls_direct(const char *name, const char *label) {
    DIR *dir = opendir("/proc");
    if (!dir) return;
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char path[160], comm[64] = {0};
        snprintf(path, sizeof(path), "/proc/%s/comm", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (fgets(comm, sizeof(comm), f)) { char *nl = strchr(comm, '\n'); if (nl) *nl = 0; }
        fclose(f);
        if (strcmp(comm, name) != 0) continue;
        snprintf(path, sizeof(path), "/proc/%s/task", de->d_name);
        DIR *td = opendir(path);
        if (!td) continue;
        struct dirent *te;
        while ((te = readdir(td)) != NULL) {
            if (te->d_name[0] < '0' || te->d_name[0] > '9') continue;
            char tcomm[64] = {0}, stat[512] = {0}, syscall[256] = {0}, wchan[128] = {0};
            char stack[1024] = {0};
            snprintf(path, sizeof(path), "/proc/%s/task/%s/comm", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { if (fgets(tcomm, sizeof(tcomm), f)) { char *nl = strchr(tcomm, '\n'); if (nl) *nl = 0; } fclose(f); }
            snprintf(path, sizeof(path), "/proc/%s/task/%s/stat", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { (void)fgets(stat, sizeof(stat), f); fclose(f); }
            snprintf(path, sizeof(path), "/proc/%s/task/%s/syscall", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { (void)fgets(syscall, sizeof(syscall), f); fclose(f); }
            snprintf(path, sizeof(path), "/proc/%s/task/%s/wchan", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) { (void)fgets(wchan, sizeof(wchan), f); fclose(f); }
            snprintf(path, sizeof(path), "/proc/%s/task/%s/stack", de->d_name, te->d_name);
            f = fopen(path, "r");
            if (f) {
                size_t used = 0;
                while (used + 1 < sizeof(stack) && fgets(stack + used, sizeof(stack) - used, f)) {
                    used = strlen(stack);
                }
                fclose(f);
            }
            char state = '?'; unsigned long utime = 0, stime = 0;
            char *rp = strrchr(stat, ')');
            if (rp) sscanf(rp + 2, "%c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %lu %lu",
                           &state, &utime, &stime);
            klog("aemu-%s: tid=%s comm=%s state=%c utime=%lu stime=%lu syscall=%s wchan=%s\n",
                 label, te->d_name, tcomm, state, utime, stime, syscall, wchan);
            for (int fd = 0; fd < 256; fd++) {
                char linkpath[192], target[256];
                snprintf(linkpath, sizeof(linkpath), "/proc/%s/fd/%d", de->d_name, fd);
                ssize_t n = readlink(linkpath, target, sizeof(target) - 1);
                if (n <= 0) continue;
                target[n] = 0;
                klog("aemu-%s-fd: %d -> %s\n", label, fd, target);
                log_unix_socket_for(label, target);
                const char *sock = strstr(target, "socket:[");
                if (sock) {
                    char inode[32];
                    snprintf(inode, sizeof(inode), "%s", sock + 8);
                    char *close = strchr(inode, ']');
                    if (close) *close = 0;
                    log_socket_peers(label, inode);
                }
            }
            if (stack[0]) klog("aemu-%s-stack: tid=%s %s", label, te->d_name, stack);
            char status[256];
            snprintf(status, sizeof(status), "/proc/%s/status", de->d_name);
            f = fopen(status, "r");
            if (f) {
                char line[256];
                while (fgets(line, sizeof(line), f)) {
                    if (!strncmp(line, "Name:", 5) || !strncmp(line, "State:", 6) ||
                        !strncmp(line, "Threads:", 8) || !strncmp(line, "SigQ:", 5) ||
                        !strncmp(line, "SigPnd:", 7) || !strncmp(line, "ShdPnd:", 7))
                        klog("aemu-%s-status: %s", label, line);
                }
                fclose(f);
            }
            char maps[256];
            snprintf(maps, sizeof(maps), "/proc/%s/maps", de->d_name);
            f = fopen(maps, "r");
            if (f) {
                char line[512];
                while (fgets(line, sizeof(line), f)) {
                    if (strstr(line, "libEGL") || strstr(line, "libgsl") ||
                        strstr(line, "gralloc") || strstr(line, "libbinder") ||
                        strstr(line, "libsurfaceflinger") || strstr(line, "libui.so"))
                        klog("aemu-%s-maps: %s", label, line);
                }
                fclose(f);
            }
        }
        closedir(td);
    }
    closedir(dir);
}

static void run_sf_stall_evidence(void) {
    static int last_uptime = -1;
    static int sysrq_done;
    int uptime = read_uptime();
    if (uptime < 60 || (last_uptime >= 0 && uptime - last_uptime < 10)) return;
    last_uptime = uptime;
    sample_thread_regs("surfaceflinger");
    dump_task_syscalls_direct("surfaceflinger", "sf-task");
    if (!sysrq_done && uptime >= 90) {
        sysrq_done = 1;
        int fd = open("/proc/sysrq-trigger", O_WRONLY);
        if (fd >= 0) {
            (void)write(fd, "t", 1);
            close(fd);
            boot_marker("AEMU: sysrq task dump requested\n");
        }
    }
}

static int kill_process_by_comm(const char *comm) {
    DIR *dir = opendir("/proc");
    if (!dir) return 0;
    struct dirent *de;
    int killed = 0;
    while ((de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char path[128], name[64];
        snprintf(path, sizeof(path), "/proc/%s/comm", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (!fgets(name, sizeof(name), f)) { fclose(f); continue; }
        fclose(f);
        name[strcspn(name, "\n")] = 0;
        if (strcmp(name, comm)) continue;
        if (kill((pid_t)atoi(de->d_name), SIGTERM) == 0) killed++;
    }
    closedir(dir);
    return killed;
}

static int process_maps_contains(const char *comm, const char *needle) {
    DIR *dir = opendir("/proc");
    if (!dir) return 0;
    struct dirent *de;
    int found = 0;
    while (!found && (de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char path[128], line[512], name[64];
        snprintf(path, sizeof(path), "/proc/%s/comm", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (!fgets(name, sizeof(name), f)) { fclose(f); continue; }
        fclose(f);
        name[strcspn(name, "\n")] = 0;
        if (strcmp(name, comm)) continue;
        snprintf(path, sizeof(path), "/proc/%s/maps", de->d_name);
        f = fopen(path, "r");
        if (!f) continue;
        while (fgets(line, sizeof(line), f)) {
            if (strstr(line, needle)) { found = 1; break; }
        }
        fclose(f);
    }
    closedir(dir);
    return found;
}

static void heartbeat_loop(void) {
    int dmesg_started = 0;
    int display_restarted = 0;
    int zygote_started = 0;
    int bootanim_killed = 0;
    int boot_announced = 0;
    for (;;) {
        ensure_dev_aliases();
        if (!display_restarted && read_uptime() >= 15 && access("/dev/graphics/fb0", F_OK) == 0) {
            char *args[] = {"toolbox", "setprop", "aemu.display.ready2", "1", NULL};
            spawn_to_console("/system/bin/toolbox", args);
            display_restarted = 1;
            boot_marker("AEMU: requested surfaceflinger start\n");
        }
        if (display_restarted && !zygote_started && read_uptime() >= 16) {
            // SurfaceFlinger publishes its binder service before readyToRun()
            // creates the client control block.  Starting zygote on service
            // registration alone makes system_server dereference a null heap.
            if (process_maps_contains("surfaceflinger", "Client control-block")) {
                char *args[] = {"toolbox", "setprop", "aemu.display.ready3", "1", NULL};
                spawn_to_console("/system/bin/toolbox", args);
                zygote_started = 1;
                boot_marker("AEMU: SurfaceFlinger control block ready, starting zygote\n");
            }
        }
        if (zygote_started && !bootanim_killed && boot_completed()) {
            char *args[] = {"toolbox", "setprop", "service.bootanim.exit", "1", NULL};
            spawn_to_console("/system/bin/toolbox", args);
            kill_process_by_comm("bootanimation");
            bootanim_killed = 1;
            boot_marker("AEMU: released boot animation surface\n");
        }
        if (!boot_announced && boot_completed()) {
            boot_marker("AEMU: sys.boot_completed=1\n");
            boot_announced = 1;
        }
        raise_printk();
        if (cmdline_has("aemu.debug=1")) {
            log_thread_pc("surfaceflinger");
            run_zygote_strace();
        }
        fb_pan_tick();
        if (cmdline_has("aemu.evidence=1")) {
            run_sf_stall_evidence();
            run_zygote_evidence();
            // run_surfaceflinger_strace();
            dump_framebuffer_evidence();
            run_fb_evidence_shell();
            run_display_state_evidence();
            log_thread_pc("zygote");
            log_thread_pc("surfaceflinger");
            log_thread_pc("system_server");
        }
        // Never start a second servicemanager next to init's child. It can
        // race for the binder context and make the crash evidence ambiguous.
        if (cmdline_has("aemu.debug=1")) run_sm_probe();
        if (cmdline_has("aemu.debug=1") && read_uptime() >= 40) run_service_list();
        int zygote = process_zygote();
        int servicemanager = process_named("servicemanager");
        int surfaceflinger = process_named("surfaceflinger");
        int media = process_named("mediaserver");
        boot_marker("AEMU: alive uptime=%d procs=%d zygote=%s servicemanager=%s surfaceflinger=%s media=%s\n",
                    read_uptime(), process_count(),
                    zygote ? "up" : "down",
                    servicemanager ? "up" : "down",
                    surfaceflinger ? "up" : "down",
                    media ? "up" : "down");
        if (!dmesg_started) {
            const char *paths[] = {"/system/bin/dmesg", "/bin/dmesg", "/sbin/dmesg"};
            for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
                if (access(paths[i], X_OK) != 0) continue;
                char *args[] = {(char *)paths[i], "-w", NULL};
                spawn_to_console(paths[i], args);
                dmesg_started = 1;
                break;
            }
        }
        sleep(5);
    }
}

static int android_sdk_from_build_prop(void) {
    FILE *f = fopen("/system/build.prop", "r");
    if (!f) return -1;
    char line[256];
    int sdk = -1;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "ro.build.version.sdk=", 21) == 0) {
            sdk = atoi(line + 21);
            break;
        }
    }
    fclose(f);
    return sdk;
}

// Android 7 and older bionic maps /dev/__properties__ as a regular file.
// Android 8+ init creates a directory itself. Pre-creating the wrong type is
// fatal (EISDIR in old linker), so choose from the ROM's SDK level.
static void prepare_property_area(void) {
    int sdk = android_sdk_from_build_prop();
    if (sdk <= 0 || sdk > 25) {
        klog("aemu-init: property-area sdk=%d left to init\n", sdk);
        return;
    }
    int fd = open("/dev/__properties__", O_RDWR | O_CREAT, 0666);
    if (fd < 0) {
        klog("aemu-init: property-area create failed: %s\n", strerror(errno));
        return;
    }
    if (ftruncate(fd, 128 * 1024) != 0)
        klog("aemu-init: property-area ftruncate failed: %s\n", strerror(errno));
    (void)chmod("/dev/__properties__", 0666);
    /* Android 7 and older bionic inherits the property area as an open fd.
     * The vendor init still owns property_service, but its children expect
     * this workspace variable. Keep the fd across exec and pass its number. */
    char workspace[64];
    snprintf(workspace, sizeof(workspace), "%d,%d", fd, 128 * 1024);
    if (setenv("ANDROID_PROPERTY_WORKSPACE", workspace, 1) != 0)
        klog("aemu-init: property-area setenv failed: %s\n", strerror(errno));
    else
        klog("aemu-init: property-area sdk=%d fd=%d workspace=%s\n", sdk, fd, workspace);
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
    // Do not create /dev/__properties__ blindly here. Android 7 and older
    // bionic expects a regular file; Android 8+ init creates a directory.
    // prepare_property_area() chooses the correct type after /system mounts.
    mkdir_p("/dev/binderfs", 0755);
    mkdir_p("/data/property", 0700);
    mkdir_p("/data/misc/keystore", 0770);
    (void)chown("/data/misc/keystore", 1017, 1017);
    if (mount("binder", "/dev/binderfs", "binder", 0, NULL) != 0 && errno != EBUSY)
        klog("aemu-init: binderfs mount failed: %s\n", strerror(errno));
    setup_binderfs();
    if (access("/dev/console", F_OK) != 0) (void)mknod("/dev/console", S_IFCHR | 0600, makedev(5, 1));
    if (access("/dev/null", F_OK) != 0) (void)mknod("/dev/null", S_IFCHR | 0666, makedev(1, 3));

    mount_if_needed("devtmpfs", "/dev", "devtmpfs", 0, "mode=0755");
    // devtmpfs hides anything created under /dev before this mount. Recreate
    // the Android graphics directory and its fb0 aliases afterwards; old
    // FramebufferNativeWindow only opens /dev/graphics/fb0 and null-derefs if
    // that path is missing.
    mkdir_p("/dev/graphics", 0755);
    (void)unlink("/dev/graphics/fb0");
    (void)unlink("/dev/graphics/fb1");
    (void)symlink("/dev/fb0", "/dev/graphics/fb0");
    (void)symlink("/dev/fb0", "/dev/graphics/fb1");
    (void)chmod("/dev/graphics/fb0", 0666);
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

    // Imported ZIPs may place vendor/product trees inside the system image.
    // Older Android init looks for them at the guest root, so expose the
    // standard mount points as symlinks when the tree is present.
    const char *subpartitions[] = {"vendor", "product", "system_ext", "odm"};
    for (size_t i = 0; i < sizeof(subpartitions) / sizeof(subpartitions[0]); i++) {
        char source[64], target[64];
        snprintf(source, sizeof(source), "/system/%s", subpartitions[i]);
        snprintf(target, sizeof(target), "/%s", subpartitions[i]);
        if (access(source, F_OK) == 0) {
            (void)unlink(target);
            (void)symlink(source, target);
        }
    }

    (void)chmod("/dev", 0755);
    (void)symlink("/dev/fb0", "/dev/graphics/fb0");
    (void)symlink("/dev/fb0", "/dev/graphics/fb1");
    (void)chmod("/dev/fb0", 0666);
    (void)chmod("/dev/graphics/fb0", 0666);
    mkdir_p("/dev/log", 0777);
    (void)chmod("/dev/kmsg", 0666);
    ensure_dev_aliases();
    reset_dalvik_cache_if_requested();
    skip_surfaceflinger_barrier_wait();
    install_virtual_hal_overlay();
    check_binder();
    start_log_readers();
    make_misc_node("ashmem", 0666);
    make_misc_node("binder", 0666);
    make_misc_node("hwbinder", 0666);
    make_misc_node("vndbinder", 0666);
    make_misc_node("ion", 0666);
    (void)symlink("/dev/fb0", "/dev/graphics/fb0");
    (void)symlink("/dev/fb0", "/dev/graphics/fb1");
    if (access("/dev/binder", F_OK) != 0) {
        int rc = mknod("/dev/binder", S_IFCHR | 0666, makedev(10, 60));
        klog("aemu-init: binder fallback 10:60 rc=%d errno=%d exists=%d\n",
             rc, errno, access("/dev/binder", F_OK) == 0);
    }

    if (access("/dev/fb0", F_OK) == 0) {
        klog("aemu-init: stage=fb0-present\n");
    } else {
        klog("aemu-init: stage=fb0-missing\n");
    }
    boot_marker("AEMU: userspace reached\n");
    pid_t heartbeat = fork();
    if (heartbeat == 0) heartbeat_loop();
    setenv("PATH", "/sbin:/system/sbin:/system/bin:/system/xbin", 1);
    setenv("LD_LIBRARY_PATH", "/lib:/usr/lib:/vendor/lib:/system/lib", 1);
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
    apply_boot_sysctls();
    prepare_property_area();
    log_cpu_evidence();
    run_boot_evidence();
    if (cmdline_has("aemu.debug=1")) run_debug_boot_evidence();
    const char *target = android_init ? android_init : probe;
    boot_marker("AEMU: init exec target=%s\n", target);
    klog("aemu-init: stage=exec-userspace target=%s\n", target);
    char *args[] = {"/init", NULL};
    execv(target, args);
    klog("aemu-init: stage=failed reason=exec-userspace errno=%d (%s)\n", errno, strerror(errno));
    for (;;) sleep(3600);
}
