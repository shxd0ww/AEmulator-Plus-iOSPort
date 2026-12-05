#include "aemu_syscall.h"

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <stdlib.h>
#endif

#define AEMU_PATH_MAX 4096
#define AEMU_GUEST_BASE 0x10000u
#define AEMU_GUEST_LIMIT 0x1000000u
#define AEMU_STACK_TOP 0x800000u
#define AEMU_BRK_START 0x20000u
#define AEMU_FB_BASE 0x400000u
#define AEMU_FB_FD 100
#define AEMU_FBIOFLUSH 0x4601u
#define AEMU_MAX_FDS 128

#define AEMU_AT_FDCWD (-100)
#define AEMU_O_CLOEXEC 02000000
#define AEMU_ENOSYS 38
#define AEMU_ENOENT 2
#define AEMU_EACCES 13
#define AEMU_EINVAL 22
#define AEMU_EFAULT 14
#define AEMU_ENOTTY 25

#define AEMU_ARM_EXIT 1u
#define AEMU_ARM_READ 3u
#define AEMU_ARM_WRITE 4u
#define AEMU_ARM_OPEN 5u
#define AEMU_ARM_CLOSE 6u
#define AEMU_ARM_LSEEK 19u
#define AEMU_ARM_GETPID 20u
#define AEMU_ARM_ACCESS 33u
#define AEMU_ARM_BRK 45u
#define AEMU_ARM_MMAP 90u
#define AEMU_ARM_MUNMAP 91u
#define AEMU_ARM_UNAME 122u
#define AEMU_ARM_MPROTECT 125u
#define AEMU_ARM_READV 145u
#define AEMU_ARM_WRITEV 146u
#define AEMU_ARM_GETUID 199u
#define AEMU_ARM_GETGID 200u
#define AEMU_ARM_GETEUID 201u
#define AEMU_ARM_GETEGID 202u
#define AEMU_ARM_GETTID 224u
#define AEMU_ARM_IOCTL 54u
#define AEMU_ARM_FUTEX 240u
#define AEMU_ARM_EXIT_GROUP 248u
#define AEMU_ARM_SET_TID_ADDRESS 256u
#define AEMU_ARM_CLOCK_GETTIME 263u
#define AEMU_ARM_OPENAT 322u
#define AEMU_ARM_FSTATAT64 327u
#define AEMU_ARM_SET_ROBUST_LIST 338u
#define AEMU_ARM_GETRANDOM 384u
#define AEMU_ARM_MMAP2 192u
#define AEMU_ARM_FSTAT64 197u
#define AEMU_ARM_GETTIMEOFDAY 78u
#define AEMU_ARM_NANOSLEEP 162u
#define AEMU_ARM_SCHED_YIELD 158u
#define AEMU_ARM_MADVISE 220u
#define AEMU_ARM_PRLIMIT64 369u

struct AemuSyscall {
    char root[AEMU_PATH_MAX];
    size_t root_length;
    const aemu_callbacks *callbacks;
    const aemu_framebuffer *framebuffer;
    AemuMemoryOps memory;
    int fb_fd;
    uint32_t brk;
    uint32_t mmap_next;
    int fds[AEMU_MAX_FDS];
    int fd_count;
    int strace;
};

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void log_message(AemuSyscall *s, const char *format, ...) {
    char buffer[512];
    va_list ap;
    va_start(ap, format);
    vsnprintf(buffer, sizeof(buffer), format, ap);
    va_end(ap);
    if (s->callbacks && s->callbacks->on_log) s->callbacks->on_log(s->callbacks->user, buffer);
}

static void trace_syscall(AemuSyscall *s, uint32_t number, uint32_t a0, uint32_t a1, uint32_t a2) {
    if (!s->strace) return;
    log_message(s, "strace: nr=%u a0=%u a1=%u a2=%u", number, a0, a1, a2);
}

static int normalize_guest_path(const char *input, char *output, size_t capacity) {
    if (!input || !*input || capacity < 2) return -AEMU_EINVAL;
    char scratch[AEMU_PATH_MAX];
    if (input[0] == '/') {
        snprintf(scratch, sizeof(scratch), "%s", input);
    } else {
        snprintf(scratch, sizeof(scratch), "/%s", input);
    }
    size_t out = 0;
    output[out++] = '/';
    const char *p = scratch;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != '/') p++;
        size_t length = (size_t)(p - start);
        if (length == 1 && start[0] == '.') continue;
        if (length == 2 && start[0] == '.' && start[1] == '.') {
            while (out > 1 && output[out - 1] != '/') out--;
            if (out > 1) out--;
            continue;
        }
        if (out + length + 2 > capacity) return -36; /* ENAMETOOLONG */
        if (out > 1) output[out++] = '/';
        memcpy(output + out, start, length);
        out += length;
    }
    output[out] = 0;
    return 0;
}

static int is_emulated_device(const char *path) {
    return strcmp(path, "/dev/null") == 0 || strcmp(path, "/dev/zero") == 0 ||
           strcmp(path, "/dev/urandom") == 0 || strcmp(path, "/dev/random") == 0;
}

static int resolve_host_path(AemuSyscall *s, const char *guest, char *host, size_t capacity) {
    char normalized[AEMU_PATH_MAX];
    int rc = normalize_guest_path(guest, normalized, sizeof(normalized));
    if (rc != 0) return rc;
    if (is_emulated_device(normalized)) {
        snprintf(host, capacity, "%s", normalized);
        return 0;
    }
    if (strncmp(normalized, "/proc", 5) == 0 || strncmp(normalized, "/sys", 4) == 0) {
        return -AEMU_ENOENT;
    }
    if (s->root_length == 0) {
        snprintf(host, capacity, "%s", normalized);
    } else {
        snprintf(host, capacity, "%s%s", s->root, normalized);
    }
    return 0;
}

static int add_fd(AemuSyscall *s, int fd) {
    if (s->fd_count < AEMU_MAX_FDS) s->fds[s->fd_count++] = fd;
    return fd;
}

static int remove_fd(AemuSyscall *s, int fd) {
    for (int i = 0; i < s->fd_count; i++) {
        if (s->fds[i] == fd) {
            s->fds[i] = s->fds[--s->fd_count];
            return 0;
        }
    }
    return -1;
}

static int guest_read(AemuSyscall *s, uint32_t address, void *buffer, size_t length) {
    if (!s->memory.read_memory) return -AEMU_EFAULT;
    return s->memory.read_memory(s->memory.opaque, address, buffer, length);
}

static int guest_write(AemuSyscall *s, uint32_t address, const void *buffer, size_t length) {
    if (!s->memory.write_memory) return -AEMU_EFAULT;
    return s->memory.write_memory(s->memory.opaque, address, buffer, length);
}

static int output(AemuSyscall *s, const char *bytes, size_t length) {
    if (s->callbacks && s->callbacks->on_output) {
        s->callbacks->on_output(s->callbacks->user, bytes, length);
        return (int)length;
    }
    return (int)length;
}

static uint32_t do_openat(AemuSyscall *s, uint32_t dirfd, uint32_t path_address, uint32_t flags, uint32_t mode) {
    if ((int32_t)dirfd != AEMU_AT_FDCWD) return (uint32_t)-AEMU_ENOSYS;
    char guest[AEMU_PATH_MAX];
    if (guest_read(s, path_address, guest, sizeof(guest) - 1) != 0) return (uint32_t)-AEMU_EFAULT;
    guest[sizeof(guest) - 1] = 0;
    if (s->framebuffer && strcmp(guest, "/dev/fb0") == 0) {
        s->fb_fd = AEMU_FB_FD;
        return AEMU_FB_FD;
    }
    char host[AEMU_PATH_MAX];
    int rc = resolve_host_path(s, guest, host, sizeof(host));
    if (rc != 0) return (uint32_t)rc;
    int host_flags = (int)(flags & ~AEMU_O_CLOEXEC);
    int fd = open(host, host_flags, (mode_t)mode);
    if (fd < 0) return (uint32_t)-errno;
    add_fd(s, fd);
    return (uint32_t)fd;
}

static uint32_t do_read(AemuSyscall *s, uint32_t fd, uint32_t buffer_address, uint32_t length) {
    if (fd == 0) return 0;
    if (length == 0) return 0;
    if (length > 1u << 20) return (uint32_t)-AEMU_EINVAL;
    uint8_t *buffer = (uint8_t *)malloc(length);
    if (!buffer) return (uint32_t)-12;
    ssize_t got = read((int)fd, buffer, length);
    if (got < 0) {
        int error = errno;
        free(buffer);
        return (uint32_t)-error;
    }
    if (got > 0 && guest_write(s, buffer_address, buffer, (size_t)got) != 0) {
        free(buffer);
        return (uint32_t)-AEMU_EFAULT;
    }
    free(buffer);
    return (uint32_t)got;
}

static uint32_t do_write(AemuSyscall *s, uint32_t fd, uint32_t buffer_address, uint32_t length) {
    if ((int)fd == s->fb_fd && s->fb_fd != 0) {
        aemu_syscall_present(s);
        return length;
    }
    if (length == 0) return 0;
    if (length > 1u << 20) return (uint32_t)-AEMU_EINVAL;
    uint8_t *buffer = (uint8_t *)malloc(length);
    if (!buffer) return (uint32_t)-12;
    if (guest_read(s, buffer_address, buffer, length) != 0) {
        free(buffer);
        return (uint32_t)-AEMU_EFAULT;
    }
    if (fd == 1 || fd == 2) {
        int written = output(s, (const char *)buffer, length);
        free(buffer);
        return (uint32_t)written;
    }
    ssize_t written = write((int)fd, buffer, length);
    int error = written < 0 ? errno : 0;
    free(buffer);
    return written < 0 ? (uint32_t)-error : (uint32_t)written;
}

static uint32_t do_writev(AemuSyscall *s, uint32_t fd, uint32_t iov_address, uint32_t count) {
    if (count > 64) return (uint32_t)-AEMU_EINVAL;
    uint32_t total = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint8_t iov[8];
        if (guest_read(s, iov_address + i * 8, iov, sizeof(iov)) != 0) return (uint32_t)-AEMU_EFAULT;
        uint32_t base = rd32(iov);
        uint32_t length = rd32(iov + 4);
        uint32_t written = do_write(s, fd, base, length);
        if ((int32_t)written < 0) return written;
        total += written;
    }
    return total;
}

static uint32_t do_readv(AemuSyscall *s, uint32_t fd, uint32_t iov_address, uint32_t count) {
    if (count > 64) return (uint32_t)-AEMU_EINVAL;
    uint32_t total = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint8_t iov[8];
        if (guest_read(s, iov_address + i * 8, iov, sizeof(iov)) != 0) return (uint32_t)-AEMU_EFAULT;
        uint32_t base = rd32(iov);
        uint32_t length = rd32(iov + 4);
        uint32_t got = do_read(s, fd, base, length);
        if ((int32_t)got < 0) return got;
        total += got;
        if (got < length) break;
    }
    return total;
}

static uint32_t do_uname(AemuSyscall *s, uint32_t address) {
    uint8_t uts[6 * 65];
    memset(uts, 0, sizeof(uts));
    const char *values[6] = {"Linux", "aemu-ios", "5.15.0-aemu", "#1", "armv7l", "aemu"};
    for (int i = 0; i < 6; i++) {
        size_t length = strlen(values[i]);
        if (length > 64) length = 64;
        memcpy(uts + i * 65, values[i], length);
    }
    return guest_write(s, address, uts, sizeof(uts)) == 0 ? 0 : (uint32_t)-AEMU_EFAULT;
}

static uint32_t do_clock_gettime(AemuSyscall *s, uint32_t clock_id, uint32_t address) {
    (void)clock_id;
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) return (uint32_t)-errno;
    uint32_t value[2] = {(uint32_t)ts.tv_sec, (uint32_t)ts.tv_nsec};
    return guest_write(s, address, value, sizeof(value)) == 0 ? 0 : (uint32_t)-AEMU_EFAULT;
}

static uint32_t do_gettimeofday(AemuSyscall *s, uint32_t address) {
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) return (uint32_t)-errno;
    uint32_t value[2] = {(uint32_t)tv.tv_sec, (uint32_t)tv.tv_usec};
    return guest_write(s, address, value, sizeof(value)) == 0 ? 0 : (uint32_t)-AEMU_EFAULT;
}

static uint32_t do_getrandom(AemuSyscall *s, uint32_t address, uint32_t length) {
    if (length > 1u << 20) return (uint32_t)-AEMU_EINVAL;
    uint8_t *buffer = (uint8_t *)malloc(length ? length : 1);
    if (!buffer) return (uint32_t)-12;
#ifdef __APPLE__
    arc4random_buf(buffer, length);
#else
    FILE *file = fopen("/dev/urandom", "rb");
    if (!file || fread(buffer, 1, length, file) != length) {
        if (file) fclose(file);
        free(buffer);
        return (uint32_t)-EIO;
    }
    fclose(file);
#endif
    int rc = guest_write(s, address, buffer, length);
    free(buffer);
    return rc == 0 ? length : (uint32_t)-AEMU_EFAULT;
}

static uint32_t do_mmap(AemuSyscall *s, uint32_t length, uint32_t fd) {
    if (s->framebuffer && (int)fd == s->fb_fd && s->fb_fd != 0) {
        uint32_t stride = s->framebuffer->stride ? s->framebuffer->stride : s->framebuffer->width * 4;
        if ((uint64_t)stride * s->framebuffer->height > (1u << 24)) return (uint32_t)-AEMU_EINVAL;
        if (length > stride * s->framebuffer->height) return (uint32_t)-AEMU_EINVAL;
        return AEMU_FB_BASE;
    }
    if (fd != (uint32_t)-1) return (uint32_t)-AEMU_ENOSYS;
    uint32_t aligned = (length + 0xFFFu) & ~0xFFFu;
    uint32_t base = (s->mmap_next + 0xFFFu) & ~0xFFFu;
    if (base + aligned > AEMU_STACK_TOP) return (uint32_t)-12;
    s->mmap_next = base + aligned;
    return base;
}

int aemu_syscall_dispatch(AemuSyscall *s, uint32_t number,
                          uint32_t a0, uint32_t a1, uint32_t a2,
                          uint32_t a3, uint32_t a4, uint32_t a5,
                          uint32_t *result, uint32_t *exit_code) {
    (void)a4;
    (void)a5;
    trace_syscall(s, number, a0, a1, a2);
    *result = 0;
    switch (number) {
        case AEMU_ARM_EXIT:
        case AEMU_ARM_EXIT_GROUP:
            *exit_code = a0 & 0xFF;
            return 1;
        case AEMU_ARM_READ:
            *result = do_read(s, a0, a1, a2);
            return 0;
        case AEMU_ARM_WRITE:
            *result = do_write(s, a0, a1, a2);
            return 0;
        case AEMU_ARM_OPEN:
            *result = do_openat(s, (uint32_t)AEMU_AT_FDCWD, a0, a1, a2);
            return 0;
        case AEMU_ARM_OPENAT:
            *result = do_openat(s, a0, a1, a2, a3);
            return 0;
        case AEMU_ARM_CLOSE:
            if ((int)a0 == s->fb_fd && s->fb_fd != 0) {
                s->fb_fd = 0;
            } else if (remove_fd(s, (int)a0) == 0) {
                close((int)a0);
            }
            *result = 0;
            return 0;
        case AEMU_ARM_IOCTL:
            if ((int)a0 == s->fb_fd && s->fb_fd != 0 && a1 == AEMU_FBIOFLUSH) {
                aemu_syscall_present(s);
                *result = 0;
            } else {
                *result = (uint32_t)-AEMU_ENOTTY;
            }
            return 0;
        case AEMU_ARM_LSEEK:
            *result = (uint32_t)lseek((int)a0, (off_t)(int32_t)a1, (int)a2);
            if ((int32_t)*result < 0) *result = (uint32_t)-errno;
            return 0;
        case AEMU_ARM_ACCESS: {
            char guest[AEMU_PATH_MAX], host[AEMU_PATH_MAX];
            if (guest_read(s, a0, guest, sizeof(guest) - 1) != 0) {
                *result = (uint32_t)-AEMU_EFAULT;
                return 0;
            }
            guest[sizeof(guest) - 1] = 0;
            int rc = resolve_host_path(s, guest, host, sizeof(host));
            *result = rc != 0 ? (uint32_t)rc : (access(host, (int)a1) == 0 ? 0 : (uint32_t)-errno);
            return 0;
        }
        case AEMU_ARM_BRK: {
            if (a0 != 0) {
                if (a0 < AEMU_BRK_START || a0 > AEMU_STACK_TOP) {
                    *result = s->brk;
                    return 0;
                }
                s->brk = a0;
            }
            *result = s->brk;
            return 0;
        }
        case AEMU_ARM_MMAP:
        case AEMU_ARM_MMAP2:
            *result = do_mmap(s, a1, a4);
            return 0;
        case AEMU_ARM_MUNMAP:
        case AEMU_ARM_MPROTECT:
        case AEMU_ARM_MADVISE:
            *result = 0;
            return 0;
        case AEMU_ARM_UNAME:
            *result = do_uname(s, a0);
            return 0;
        case AEMU_ARM_GETPID:
        case AEMU_ARM_GETTID:
            *result = 1;
            return 0;
        case AEMU_ARM_GETUID:
        case AEMU_ARM_GETEUID:
        case AEMU_ARM_GETGID:
        case AEMU_ARM_GETEGID:
            *result = 0;
            return 0;
        case AEMU_ARM_CLOCK_GETTIME:
            *result = do_clock_gettime(s, a0, a1);
            return 0;
        case AEMU_ARM_GETTIMEOFDAY:
            *result = do_gettimeofday(s, a0);
            return 0;
        case AEMU_ARM_GETRANDOM:
            *result = do_getrandom(s, a0, a1);
            return 0;
        case AEMU_ARM_WRITEV:
            *result = do_writev(s, a0, a1, a2);
            return 0;
        case AEMU_ARM_READV:
            *result = do_readv(s, a0, a1, a2);
            return 0;
        case AEMU_ARM_FSTAT64:
        case AEMU_ARM_FSTATAT64:
            *result = 0;
            return 0;
        case AEMU_ARM_NANOSLEEP:
        case AEMU_ARM_SCHED_YIELD:
        case AEMU_ARM_SET_TID_ADDRESS:
        case AEMU_ARM_SET_ROBUST_LIST:
        case AEMU_ARM_PRLIMIT64:
            *result = 0;
            return 0;
        case AEMU_ARM_FUTEX:
            *result = (uint32_t)-AEMU_ENOSYS;
            return 0;
        default:
            log_message(s, "aemu: unsupported syscall %u", number);
            *result = (uint32_t)-AEMU_ENOSYS;
            return 0;
    }
}

AemuSyscall *aemu_syscall_create(const char *sandbox_root, const aemu_callbacks *callbacks,
                                 const AemuMemoryOps *memory, const aemu_framebuffer *framebuffer) {
    AemuSyscall *s = (AemuSyscall *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->callbacks = callbacks;
    s->framebuffer = framebuffer;
    s->fb_fd = 0;
    if (memory) s->memory = *memory;
    if (sandbox_root && *sandbox_root) {
        snprintf(s->root, sizeof(s->root), "%s", sandbox_root);
        s->root_length = strlen(s->root);
        while (s->root_length > 1 && s->root[s->root_length - 1] == '/') {
            s->root[--s->root_length] = 0;
        }
    }
    s->brk = AEMU_BRK_START;
    s->mmap_next = AEMU_BRK_START;
    s->strace = getenv("AEMU_STRACE") != NULL;
    return s;
}

void aemu_syscall_present(AemuSyscall *s) {
    if (!s || !s->framebuffer || !s->framebuffer->pixels) return;
    const aemu_framebuffer *fb = s->framebuffer;
    uint32_t stride = fb->stride ? fb->stride : fb->width * 4;
    size_t length = (size_t)stride * fb->height;
    if (length == 0 || length > (1u << 24)) return;
    if (guest_read(s, AEMU_FB_BASE, fb->pixels, length) != 0) return;
    if (fb->present) fb->present(fb->user, fb->pixels, fb->width, fb->height, stride);
}

void aemu_syscall_destroy(AemuSyscall *s) {
    if (!s) return;
    for (int i = 0; i < s->fd_count; i++) {
        if (s->fds[i] > 2) close(s->fds[i]);
    }
    free(s);
}
