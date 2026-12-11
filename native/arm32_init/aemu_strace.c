/* Minimal ARM32 syscall tracer for Android guests.
 *
 * The ROM under test may not ship strace. This static helper uses ptrace
 * directly, so it runs on the Android kernel without bionic or the ROM's
 * linker. It logs every syscall entry/exit and marks negative returns.
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ptrace.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <asm/ptrace.h>
#include <unistd.h>

static FILE *out;
static int in_syscall;
static unsigned long entry_no;
static unsigned long entry_args[6];

static const char *syscall_name(unsigned long nr) {
    switch (nr) {
    case 1: return "exit"; case 2: return "fork"; case 3: return "read";
    case 4: return "write"; case 5: return "open"; case 6: return "close";
    case 9: return "link"; case 10: return "unlink"; case 11: return "execve";
    case 12: return "chdir"; case 14: return "mknod"; case 15: return "chmod";
    case 19: return "lseek"; case 20: return "getpid"; case 21: return "mount";
    case 23: return "setuid"; case 24: return "getuid"; case 26: return "ptrace";
    case 33: return "access"; case 37: return "kill"; case 39: return "mkdir";
    case 41: return "dup"; case 42: return "pipe"; case 45: return "brk";
    case 49: return "geteuid"; case 54: return "ioctl"; case 55: return "fcntl";
    case 57: return "setpgid"; case 60: return "umask"; case 63: return "dup2";
    case 64: return "getppid"; case 66: return "setsid"; case 67: return "sigaction";
    case 70: return "setreuid"; case 71: return "setregid"; case 72: return "sigsuspend";
    case 74: return "sethostname"; case 75: return "setrlimit"; case 76: return "getrlimit";
    case 78: return "gettimeofday"; case 80: return "getgroups"; case 81: return "setgroups";
    case 82: return "select"; case 83: return "symlink"; case 85: return "readlink";
    case 91: return "munmap"; case 92: return "truncate"; case 93: return "ftruncate";
    case 94: return "fchmod"; case 95: return "fchown"; case 99: return "statfs";
    case 100: return "fstatfs"; case 102: return "socketcall"; case 103: return "syslog";
    case 106: return "stat"; case 107: return "lstat"; case 108: return "fstat";
    case 114: return "wait4"; case 116: return "sysinfo"; case 118: return "fsync";
    case 120: return "clone"; case 122: return "uname"; case 125: return "mprotect";
    case 126: return "sigprocmask"; case 132: return "getpgid"; case 133: return "fchdir";
    case 136: return "personality"; case 141: return "getdents"; case 143: return "flock";
    case 145: return "readv"; case 146: return "writev"; case 147: return "getsid";
    case 150: return "mlock"; case 151: return "munlock"; case 152: return "mlockall";
    case 154: return "sched_setparam"; case 155: return "sched_getparam";
    case 156: return "sched_setscheduler"; case 157: return "sched_getscheduler";
    case 158: return "sched_yield"; case 162: return "nanosleep"; case 163: return "mremap";
    case 164: return "setresuid"; case 165: return "getresuid"; case 170: return "setresgid";
    case 171: return "getresgid"; case 172: return "prctl"; case 173: return "rt_sigreturn";
    case 174: return "rt_sigaction"; case 175: return "rt_sigprocmask"; case 176: return "rt_sigpending";
    case 177: return "rt_sigtimedwait"; case 178: return "rt_sigqueueinfo"; case 179: return "rt_sigsuspend";
    case 180: return "pread64"; case 181: return "pwrite64"; case 182: return "chown";
    case 183: return "getcwd"; case 184: return "capget"; case 185: return "capset";
    case 186: return "sigaltstack"; case 187: return "sendfile"; case 190: return "vfork";
    case 191: return "ugetrlimit"; case 192: return "mmap2"; case 193: return "truncate64";
    case 194: return "ftruncate64"; case 195: return "stat64"; case 196: return "lstat64";
    case 197: return "fstat64"; case 198: return "lchown32"; case 199: return "getuid32";
    case 200: return "getgid32"; case 201: return "geteuid32"; case 202: return "getegid32";
    case 203: return "setreuid32"; case 204: return "setregid32"; case 205: return "getgroups32";
    case 206: return "setgroups32"; case 207: return "fchown32"; case 208: return "setresuid32";
    case 209: return "getresuid32"; case 210: return "setresgid32"; case 211: return "getresgid32";
    case 212: return "chown32"; case 213: return "setuid32"; case 214: return "setgid32";
    case 215: return "setfsuid32"; case 216: return "setfsgid32"; case 217: return "getdents64";
    case 218: return "pivot_root"; case 219: return "mincore"; case 220: return "madvise";
    case 221: return "fcntl64"; case 224: return "gettid"; case 225: return "readahead";
    case 238: return "tkill"; case 240: return "futex"; case 241: return "sched_setaffinity";
    case 242: return "sched_getaffinity"; case 248: return "exit_group";
    case 250: return "epoll_create"; case 251: return "epoll_ctl"; case 252: return "epoll_wait";
    case 256: return "set_tid_address"; case 263: return "clock_gettime";
    case 264: return "clock_getres"; case 265: return "clock_nanosleep";
    case 266: return "statfs64"; case 267: return "fstatfs64"; case 268: return "tgkill";
    case 269: return "utimes"; case 270: return "fadvise64_64"; case 280: return "waitid";
    case 281: return "socket"; case 282: return "bind"; case 283: return "connect";
    case 284: return "listen"; case 285: return "accept"; case 286: return "getsockname";
    case 287: return "getpeername"; case 288: return "socketpair"; case 289: return "send";
    case 290: return "sendto"; case 291: return "recv"; case 292: return "recvfrom";
    case 293: return "shutdown"; case 294: return "setsockopt"; case 295: return "getsockopt";
    case 296: return "sendmsg"; case 297: return "recvmsg"; case 322: return "openat";
    case 323: return "mkdirat"; case 324: return "mknodat"; case 325: return "fchownat";
    case 326: return "futimesat"; case 327: return "fstatat64"; case 328: return "unlinkat";
    case 329: return "renameat"; case 330: return "linkat"; case 331: return "symlinkat";
    case 332: return "readlinkat"; case 333: return "fchmodat"; case 334: return "faccessat";
    case 335: return "pselect6"; case 336: return "ppoll"; case 337: return "unshare";
    case 338: return "set_robust_list"; case 339: return "get_robust_list";
    case 340: return "splice"; case 342: return "tee"; case 343: return "vmsplice";
    case 346: return "epoll_pwait"; case 348: return "utimensat"; case 349: return "signalfd";
    case 350: return "timerfd_create"; case 351: return "eventfd"; case 352: return "fallocate";
    case 355: return "signalfd4"; case 356: return "eventfd2"; case 357: return "epoll_create1";
    case 358: return "dup3"; case 359: return "pipe2"; case 360: return "inotify_init1";
    case 361: return "preadv"; case 362: return "pwritev"; case 366: return "accept4";
    case 369: return "prlimit64"; case 370: return "name_to_handle_at";
    case 371: return "open_by_handle_at"; case 372: return "clock_adjtime";
    case 373: return "syncfs"; case 374: return "sendmmsg"; case 375: return "setns";
    case 376: return "process_vm_readv"; case 377: return "process_vm_writev";
    case 378: return "kcmp"; case 379: return "finit_module"; case 380: return "sched_setattr";
    case 381: return "sched_getattr"; case 382: return "renameat2"; case 383: return "seccomp";
    case 384: return "getrandom"; case 385: return "memfd_create"; case 386: return "bpf";
    case 387: return "execveat"; case 388: return "userfaultfd"; case 389: return "membarrier";
    case 390: return "mlock2"; case 391: return "copy_file_range"; case 392: return "preadv2";
    case 393: return "pwritev2"; case 394: return "pkey_mprotect"; case 395: return "pkey_alloc";
    case 396: return "pkey_free"; case 397: return "statx"; case 398: return "rseq";
    default: return "?";
    }
}

static void emit(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vfprintf(out, fmt, ap);
    va_end(ap);
    fflush(out);
}

int main(int argc, char **argv) {
    const char *out_path = NULL;
    int i = 1;
    if (i < argc && strcmp(argv[i], "-o") == 0 && i + 1 < argc) {
        out_path = argv[i + 1];
        i += 2;
    }
    if (i >= argc) {
        fprintf(stderr, "usage: %s [-o FILE] PROGRAM [ARGS...]\n", argv[0]);
        return 2;
    }
    out = out_path ? fopen(out_path, "w") : stderr;
    if (!out) {
        perror(out_path);
        return 1;
    }

    pid_t child = fork();
    if (child < 0) {
        perror("fork");
        return 1;
    }
    if (child == 0) {
        ptrace(PTRACE_TRACEME, 0, 0, 0);
        raise(SIGSTOP);
        execv(argv[i], &argv[i]);
        _exit(127);
    }

    int status;
    if (waitpid(child, &status, 0) < 0) {
        perror("waitpid");
        return 1;
    }
    ptrace(PTRACE_SETOPTIONS, child, 0,
           PTRACE_O_TRACESYSGOOD | PTRACE_O_EXITKILL);
    emit("# trace pid=%d target=%s\n", child, argv[i]);

    for (;;) {
        if (ptrace(PTRACE_SYSCALL, child, 0, 0) < 0) break;
        if (waitpid(child, &status, 0) < 0) break;
        if (WIFEXITED(status)) {
            emit("# exit code=%d\n", WEXITSTATUS(status));
            break;
        }
        if (WIFSIGNALED(status)) {
            emit("# killed signal=%d\n", WTERMSIG(status));
            break;
        }
        if (!WIFSTOPPED(status)) continue;
        int sig = WSTOPSIG(status);
        if (sig != (SIGTRAP | 0x80)) {
            if (sig == SIGTRAP) continue;
            emit("# signal %d\n", sig);
            continue;
        }
        struct pt_regs regs;
        if (ptrace(PTRACE_GETREGS, child, 0, &regs) < 0) break;
        if (!in_syscall) {
            entry_no = regs.ARM_r7;
            entry_args[0] = regs.ARM_r0;
            entry_args[1] = regs.ARM_r1;
            entry_args[2] = regs.ARM_r2;
            entry_args[3] = regs.ARM_r3;
            entry_args[4] = regs.ARM_r4;
            entry_args[5] = regs.ARM_r5;
            in_syscall = 1;
        } else {
            long ret = (long)regs.ARM_r0;
            emit("%s(%#lx,%#lx,%#lx,%#lx,%#lx,%#lx) = %ld",
                 syscall_name(entry_no), entry_args[0], entry_args[1], entry_args[2],
                 entry_args[3], entry_args[4], entry_args[5], ret);
            if (ret < 0 && ret >= -4095) emit("  ERRNO=%ld", -ret);
            emit("\n");
            in_syscall = 0;
        }
    }
    if (out != stderr) fclose(out);
    return 0;
}
