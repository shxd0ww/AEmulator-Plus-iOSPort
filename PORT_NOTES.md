# AEmulator user-mode engine: iOS port notes

Status: **historical pre-engine audit.** This file records the original
cross-compile probes and the reasons the upstream Linux binaries cannot be
loaded directly. For the current verified engine state see
[`docs/ENGINE-STATUS.md`](docs/ENGINE-STATUS.md). Nothing here should be read
as a claim that Android boots.


## 0. Gate status (current branch)

| Gate | Status | Evidence |
|---|---|---|
| A: legacy QEMU display | **UNVERIFIED on device** | Root cause found and fixed in code: QEMU had `-display none` but no `-vnc`, and `VNCClient.connect()` was never called. VNC server/client, probe resources, visible serial log and QMP fallback delay added. iOS device run still required. |
| B1: `/dev/fb0` + SwiftUI present | **PASSED headless**; device UNVERIFIED | `tests/fb_test.elf` fills a 128x128 RGBA framebuffer and calls `ioctl(FBIOFLUSH)`. JIT and interpreter both exit 0 with two presents; `framebuffer.ppm`/`framebuffer.png` is uploaded by CI. The app has a device-only `Run /dev/fb0 test` button. |
| B2: evdev input | **NOT STARTED** | No input device yet. |
| B3: audio | **NOT STARTED** | No audio device yet. |
| C1: bionic dynamic linking | **NOT STARTED** | No linker, TLS, proc maps or file-backed MAP_FIXED. |
| C2: clone/futex/signals | **NOT STARTED** | Only `ENOSYS` for futex. |
| C3: binder daemon | **PARTIAL** | Message-boundary transport primitive passes; full `binderd`/`/dev/binder` not ported. |
| C4: ashmem/properties/logd | **NOT STARTED** | Not implemented. |
| C5: servicemanager | **NOT STARTED** | Requires C1-C4. |
| C6: zygote/SurfaceFlinger | **NOT STARTED** | Feasibility note below is the only work. |
| D: engine picker/status/rootfs/CI | **PARTIAL** | Existing engine picker and diagnostics; probe resources and framebuffer proof added. One-format rootfs extraction not done. |

## 0.1 Track A diagnosis log

### Exact code path and message

The string is inside the shipped QEMU framework:

```
$ grep -a -o "Display output is not active." ios/QemuProbe/Frameworks/qemu-x86_64-softmmu.framework/qemu-x86_64-softmmu
Display output is not active.
```

The Swift path is `QemuRunner.baseArguments` -> `-display none` -> QEMU has no
VNC server. `QemuRunner.run` never called `vnc.connect()`, so the only frame
source was the delayed QMP `screendump` fallback. When the guest has not
initialized the graphic console, QEMU answers the screendump with the
"Display output is not active" state instead of a PPM.

Command line before the fix (x86 ISO path):

```
qemu-system-x86_64 -machine pc -accel tcg,thread=single,tb-size=128
  -smp 2 -m 2048 -nodefaults -display none
  -qmp tcp:127.0.0.1:<port>,server=on,wait=off
  -serial file:Documents/serial.log -monitor none -no-reboot
  -L <bundle>/qemu -device qemu-xhci -device usb-tablet
  -device VGA,id=video0 -cpu max -cdrom <iso> -boot d
```

Display device: `VGA,id=video0` for x86; `virtio-gpu-pci,id=video0` for
ARM64/ARM. Firmware: `-L <bundle>/qemu` (edk2 files are in the framework's
resource directory; the app does not add a separate `-bios`). Boot media:
Android-x86 ISO via `-cdrom`/`-boot d`; recovery ZIP extracts `boot.img` to
kernel + initrd. Serial: `Documents/serial.log`; stderr:
`Documents/qemu-stderr.log`. The UI only showed a spinner and did not show
either file.

### Diagnosis order

a. **Display backend attached?** No. `-display none` disables the local UI and
   no `-vnc` server was started. `VNCClient` existed but was dead code. The
   QMP fallback attached after 0.5 s but could not make an uninitialized
   console produce a frame.

b. **Device match?** x86 uses `VGA`; ARM uses `virtio-gpu-pci`. No fallback
   chain yet. `ramfb`/`virtio-vga` are not selected. This remains UNVERIFIED
   on device; the code now exposes the exact device in Diagnostics.

c. **Guest output?** The serial log was written to disk but not surfaced in
   the session. The app now shows `vncStatus`, QMP diagnostic and `serial.log`
   in a scrollable panel while waiting for a frame. The bundled Alpine probe
   resources (`vmlinuz`, `initramfs`) were not in the app bundle; they are now
   included and the Diagnostics sheet has a "Boot bundled Alpine probe"
   button.

d. **Firmware/boot media?** `-L` points at the bundled `qemu` resource
   directory; the probe uses `-kernel`/`-initrd` and `console=tty0
   console=ttyS0`. Android-x86 uses `-cdrom`/`-boot d`. Recovery ZIP uses the
   extracted `boot.img` kernel/initrd and `console=ttyAMA0`/`ttyS0` from its
   command line. No device run has confirmed the firmware is readable at
   runtime.

### Fixes applied

- `-vnc 127.0.0.1:<5901..5999>` added alongside `-display none`.
- `vnc.connect(port:)` is now called after the QEMU worker starts.
- QMP fallback waits 3 s and only starts if no VNC frame arrived.
- Probe kernel/initramfs are bundled and launchable from Diagnostics.
- Session view shows engine status, QMP error and serial/stderr log while
  waiting, instead of a silent blank screen.
- `/dev/fb0` gate (B1) is independently green headless.

### Three approaches tried / recorded

1. **VNC attach** — implemented; requires an iOS device run to verify.
2. **QMP screendump** — retained as fallback, but QEMU reports
   "Display output is not active" until the guest initializes the display.
3. **Serial-first diagnosis** — implemented by surfacing `serial.log` and
   bundling the Alpine probe. This is the unblocked evidence path if VNC
   remains blank.

Track A success gate is still **UNVERIFIED** because this Linux container
cannot run the iOS arm64 QEMU framework or an iOS device. The code path and
fix are recorded; CI only proves the app builds.

## 0.2 C6 feasibility note (requested before C6)

The in-process ARM32 engine can plausibly run a **stripped Android userspace**
only after C1-C5. Without a guest linker, TLS, threads, binder, ashmem and
properties, `app_process`/zygote cannot start. Expected performance: native
ARM32 interpreter is instruction-bound; Unicorn JIT is the only practical
path for UI. SurfaceFlinger additionally needs gralloc/ashmem and a real
display transport. Fallback: keep the working QEMU system-mode path for
Android boot while the user-mode engine matures; do not claim app_process or
SurfaceFlinger until a log shows them running.

## 1. Recon

Upstream: `somerandomusernam2/AEmulator-Plus` (GPL-3.0), checkout used for the
audit: `/tmp/upstream`.

### Components

| Path | Role | Host/runtime |
|---|---|---|
| `qemu-x86/qemu/patches/` | 102 patches against QEMU 8.2.4 | `arm-linux-user`, aarch64 Linux |
| `qemu-x86/qemu/src/` | 43 added linux-user files: binder, ashmem, framebuffer, paths, ids, net, input, fwinit | Linux host ABI |
| `qemu-x86/qemu/build-android.sh` | static `qemu-arm` build in Alpine chroot | aarch64 Linux, root |
| `native/guest64/<api>/run64.c` | native ARM64 engine, no libc, raw Linux syscalls | aarch64 Linux/Android |
| `native/guest64/<api>/start.S` | `_start`, `sc` (`svc #0`), `enter_guest` | aarch64 Linux |
| `native/guest64/<api>/binderd.c` | user-space binder driver | Linux/POSIX + bionic |
| `app/src/main/java/app/aemu/core/GuestRunner.kt` | builds `dhdrun ... qemu-arm -L <root> ...` and execs it | Android |
| `app/src/main/jniLibs/arm64-v8a/libqemu_arm.so` | shipped translator | ELF64 `DYN` PIE, AArch64, Linux |
| `app/src/main/jniLibs/arm64-v8a/libaemu64_37.so` | shipped native engine | ELF64 `EXEC`, AArch64, Linux |
| `app/src/main/jniLibs/arm64-v8a/libbinderd64_37.so` | shipped binder daemon | ELF64 `EXEC`, AArch64, Linux |

### Entry points

- QEMU: `main()` in `linux-user/main.c`, then `qemu_init`/`cpu_loop`.
- Native engine: `_start` in `start.S` calls `aemu_main(u64 *sp)` in `run64.c`.
- Binder daemon: `main()` in `binderd.c`.
- Android app: `GuestRunner.cmdline()` execs `dhdrun`/`qemu-arm` as a child
  process.

### Dependencies

- QEMU: glib, zlib, pthreads, Linux headers; Alpine static build.
- Native engine: no libc for `run64.c`; Linux syscalls and `seccomp`/`SIGSYS`.
- Binder daemon: POSIX sockets, epoll, mmap, pthreads, bionic/Linux.
- Guest programs: Android bionic ELF, binder, ashmem, HAL `.so` files.

### Why this is not a drop-in

- The QEMU build is `arm-linux-user` for an aarch64 **Linux** host. QEMU
  user-mode is not supported on Darwin/iOS.
- iOS cannot `exec` the static `qemu-arm`, `aemu64` or `binderd64` binaries.
- iOS has no Linux `seccomp`/`SIGSYS`; `run64.c` uses it to trap guest syscalls.
- iOS has no Linux `fork`/`exec`, `/proc`, binder, ashmem, gralloc or HAL model.
- The shipped `.so` files are Linux ELF, not Mach-O.

## 2. Cross-compile probes

### Probe A: native `run64.c` for `arm64-apple-ios14.0`

Command (Linux clang 17):

```sh
clang -target arm64-apple-ios14.0 -ffreestanding -fno-builtin \
  -fno-stack-protector -c native/guest64/37/run64.c -o run64.o
```

Result: **compiles with warnings** (`-Wempty-body`, constant-conversion in the
`trapped[]` table). This is only an object; it contains raw Linux syscall
numbers and `svc #0`, so it is not runnable on iOS.

### Probe B: `start.S` for `arm64-apple-ios14.0`

Result: **fails** on Mach-O assembler directives:

```text
start.S:4:2: error: unknown directive
 .type _start,%function
start.S:14:2: error: unknown directive
 .type sc,%function
```

`svc #0` is the Linux syscall convention; iOS uses a different `svc` encoding
and a different syscall ABI. A Mach-O rewrite is not enough to make it work.

### Probe C: `binderd.c` for `arm64-apple-ios14.0`

Result: **fails** immediately on Linux host headers:

```text
binderd.c:10:10: fatal error: 'bits/wordsize.h' file not found
```

It also includes `<sys/epoll.h>`, `<sys/un.h>`, Linux socket and mmap semantics.

### Probe D: QEMU 8.2.4 + all AEmulator patches on macOS for iOS

`engine/aemulator/ios/probe-qemu-ios.sh` downloads QEMU 8.2.4, applies the
AEmulator patch set, and invokes QEMU's configure with the iOS SDK clang.

First attempt:

```text
== configure for iOS arm64 ==
ERROR: Unknown target name 'arm-linux-user'
```

Second attempt, forcing the feature:

```text
--enable-linux-user --target-list=arm-linux-user
ERROR: linux-user not supported on this architecture
```

This is the hard blocker: QEMU's `linux-user` build is not available for a
Darwin arm64 host. It is not a missing flag or a missing SDK. A Darwin host
backend must be added to QEMU before an iOS build is possible.

The patch probe also reports:

```text
patch failed (continuing): 0104-x86-sysenter-emulated-1.patch
```

That patch is x86-only; it is not needed for the ARM target, but the complete
patch set must be made applicable before a release build.

### Probe E: shipped binaries

`readelf` on `libqemu_arm.so`:

```text
Class: ELF64
Type: DYN (Position-Independent Executable file)
Machine: AArch64
OS/ABI: UNIX - GNU
```

`libaemu64_37.so` and `libbinderd64_37.so` are `ELF64 EXEC`, also GNU/Linux.
They are not Mach-O and cannot be loaded by the iOS app.

## 3. Fallbacks tried

| Fallback | Result |
|---|---|
| Compile `run64.c` for iOS | Object compiles; no usable syscall/seccomp host layer. |
| Compile `start.S` for iOS | Mach-O assembler rejects `.type`; `svc #0` is Linux ABI. |
| Compile `binderd.c` for iOS | Linux headers and epoll missing. |
| Load shipped `.so` | Linux ELF, not Mach-O; iOS cannot load it. |
| Use full-system UTM | Explicitly forbidden; it is also not the AEmulator engine. |
| Remote host | Not in-process; violates the stage constraint. |
| Stub `aemu_run` | Would build/link but would not run a guest; not success. |

## 4. Syscall audit

The native engine's raw syscall set is defined in
`native/guest64/37/run64.c` (`enum { NR_... }`). The main groups are:

- **Forbidden on iOS and must be emulated or stubbed:** `execve`, `fork`/`clone`
  with namespace flags, `ptrace`, `personality`, `prctl`, `seccomp`, `mount`,
  `umount2`, `reboot`, `unshare`, `setns`.
- **Needs a Darwin translation:** `openat`, `read`, `write`, `writev`,
  `pread64`, `pwrite64`, `lseek`, `fstat`, `newfstatat`, `statx`, `readlinkat`,
  `faccessat`, `faccessat2`, `mkdirat`, `mknodat`, `unlinkat`, `symlinkat`,
  `linkat`, `renameat`, `renameat2`, `chdir`, `chroot`, `getcwd`, `dup`,
  `dup3`, `fcntl`, `ioctl`, `mmap`, `munmap`, `mprotect`, `madvise`,
  `rt_sigaction`, `rt_sigprocmask`, `getpid`, `gettid`, `getuid`/`geteuid`,
  `getgid`/`getegid`, `getgroups`, `setuid`/`setgid`/`setresuid`/`setresgid`,
  `socket`/`socketpair`/`bind`/`listen`/`connect`/`accept`/`sendto`/`recvmsg`,
  `setsockopt`/`getsockopt`, `shutdown`, `memfd_create`, `timerfd_create`,
  `inotify_add_watch`, `capget`/`capset`, `setxattr` family.
- **QEMU's linux-user adds:** `clone`, `wait4`, `kill`, `tgkill`, `exit`,
  `exit_group`, signal delivery/return, `prctl`, `arch_prctl`, `set_thread_area`,
  `rseq`, `getrandom`, `clock_gettime`, `nanosleep`, `ppoll`, `select`, `poll`,
  `epoll_*`, `eventfd`, `signalfd`, `timer_*`.

A complete table has to be produced from the patched `linux-user/syscall.c`
after the source is vendored; this is not yet done.

## 5. JIT / interpreter

- Upstream QEMU is built with TCG and executable code cache. On iOS, sideload
  builds can use `MAP_JIT` + `pthread_jit_write_protect_np`; App Store builds
  cannot.
- QEMU's `--enable-tcg-interpreter` (TCI) is the interpreter fallback. It must
  be built and selected at runtime; not built yet.
- The native `guest64` engine does not use a code cache; it runs ARM64 guest
  code natively, so the JIT question applies to the ARM32 translator, not to
  `aemu64`.

## 6. Memory / address space

- Upstream QEMU patches include `0003-probe-mmap-min-addr.patch` and
  `tools/patch_i386_translator_reserved_va.py`, which already acknowledge that
  low fixed mappings are not portable.
- iOS has no fixed low-address mapping guarantee. The port must use
  `reserved_va`/`guest_base` and verify allocations at startup.
- Guest RAM and code cache sizes must be configurable under jetsam limits.

## 7. Next hypothesis

The only path that can run the AEmulator user-mode engine in-process is:

1. Vendor QEMU 8.2.4 plus the 102 AEmulator patches.
2. Add a Darwin host layer for `linux-user`: syscall dispatch, signals, mmap,
   thread/clone, paths and `/proc` emulation.
3. Replace `main()`/`exit()` with `aemu_run(...)` and a pthread wrapper.
4. Port `native/guest64` to the same host layer (or drop it for the first
   milestone and use QEMU for ARM32 and ARM64).
5. Add `aemu_ios.h`, a Swift bridge and app wiring.
6. Test with a static ARM32/ARM64 hello ELF, then a real ROM.

This is not a one-commit change. The current branch has only the source
contract, the ELF loader and the path resolver.

## 8. Verified / unverified

Verified:

- Source contract checks pass (102 patches, `arm-linux-user`, `native/guest64`).
- `run64.c` compiles as an iOS arm64 object (warnings only).
- `start.S` and `binderd.c` fail iOS compilation as described.
- Shipped `.so` files are Linux ELF, not Mach-O.

Unverified / not done:

- QEMU `arm-linux-user` iOS build.
- `aemu_run` API, Swift bridge, IPA link.
- Guest ELF execution, stdout capture, exit code.
- Restart, JIT on/off, Android binary/ROM.

## Universal ROM boot adapter (compat layer)

The full-system compatibility layer is documented in `COMPAT_NOTES.md` and
`COMPAT_MATRIX.md`. It adds:

- `RomInspector`: read-only `rom_report` from ZIP/tar metadata (props, ABI,
  SDK, OEM, Treble, fstab flags, init scripts, partitions).
- `HardwareProfileStore`: data-driven aarch64/arm32/x86_64 QEMU virt/pc
  profiles.
- `KernelMatrix`: SDK/ABI selection and reproducible kernel config fragments.
- `BootGlueBuilder`: sandbox boot bundle (`boot.json`, `fstab.aemu`,
  `init.aemu.rc`, `props.aemu`, `qemu.args`); removes forceencrypt/verity,
  prunes known hardware services, and never modifies the source ROM.
- `BootLogClassifier`/`BootPlaybook` and `CompatProfileStore`.
- Compatibility tier in the library and ROM editor.

Evidence: 81 core tests pass, including the synthetic OEM-trap ZIP. Real ROM
boot and on-device display remain UNVERIFIED; see the gate table.
