# Guest syscall layer

`aemu_syscall.c` is the in-process Linux syscall layer for the ARM guest. It
runs on the host and never executes host code supplied by the guest.

## Implemented

| Group | Calls |
|---|---|
| Process | `exit`, `exit_group`, `getpid`, `gettid`, `getuid`, `geteuid`, `getgid`, `getegid`, `set_tid_address`, `set_robust_list`, `prlimit64` |
| Memory | `brk`, `mmap`, `mmap2`, `munmap`, `mprotect`, `madvise` |
| Files | `open`, `openat`, `close`, `read`, `write`, `readv`, `writev`, `lseek`, `access` |
| Metadata | `uname`, `clock_gettime`, `gettimeofday`, `fstat64`, `fstatat64` |
| Random | `getrandom` |
| Scheduling | `nanosleep`, `sched_yield` |

Unsupported calls return `-ENOSYS` and are logged, so a guest fails loudly
instead of silently using host behaviour.

## Path sandbox

Guest absolute paths are lexically normalised and then resolved under
`aemu_config.sandbox_root`:

```
/data/app.apk   -> <sandbox>/data/app.apk
/system/build.prop -> <sandbox>/system/build.prop
/dev/null       -> host /dev/null
/proc/...       -> ENOENT for now
```

The resolver rejects `..` escapes. Symlink policy is still to be tightened;
the next revision should open the sandbox root and use `openat`/`O_NOFOLLOW`.

## Not implemented

- `clone` / threads and a real `futex`
- `execve` and guest process replacement
- `io_uring`, `epoll`, `eventfd`, `signalfd`
- Android `ashmem` and binder ioctls
- `/proc` synthesis (maps, status, mounts)
- 64-bit AArch64 syscall numbers (the current engine runs ARM32 guests)
