# In-process ARM engine: verified status

This is the current state of the engine work on `engine/aemulator-user-mode`.
It is deliberately narrower than "Android boots on iOS".

## What is verified

| Check | Evidence |
|---|---|
| Real ARM32 ELF loads and runs | `tests/hello_arm.elf` writes `hello` and exits 0 |
| Unicorn JIT path | `mode=jit`, run twice, exit 0 |
| Built-in interpreter path | `mode=interpreter`, run twice, exit 0 |
| Sandboxed file I/O | `tests/path_test.elf` opens `/data/hello.txt` under a sandbox root, reads 8 bytes, writes `sandbox\n`, exits 0 |
| Syscall layer | `openat`, `read`, `write`, `exit`, `mmap`, `brk`, `clock_gettime`, `uname`, `getrandom`, and others; see `native/ios_linux_abi/SYSCALLS.md` |
| Binder transport | `SOCK_SEQPACKET`/`SOCK_DGRAM` pair sends and receives a frame; see `native/ios_linux_abi/BINDER.md` |
| iOS static library | `libaemu_ios.a` builds for `arm64-apple-ios14.0` with Unicorn ARM32 |
| App link | Device app force-links the archive; the IPA binary contains `jit: unicorn` and `jit: interpreter` |
| IPA production | `iOS build` run `47574854133` succeeded; artifact `AEmulator-unsigned-ipa` |

The engine CI job runs the same tests on macOS and builds the iOS library.
Run IDs: `47574854133` (app + engine) and `47573753013` (engine).

## What is not verified

- Booting Android, AOSP, MIUI, TouchWiz or Sense.
- A bionic linker, `init`, `servicemanager`, `hwservicemanager`, vendor HALs,
  `gralloc`, `ashmem` or the upstream `binderd` daemon.
- The QEMU-based full-system path and the AEmulator firmware import pipeline.
- Graphics, sound, touch, network/TLS, shared memory card, themes or library
  behavior inside a running guest.

## Why the remaining work is still large

The engine currently executes a static ARM32 ELF. Android userland adds:

1. A guest linker that loads bionic and vendor `.so` files.
2. A process model (`clone`, `futex`, signals) and `/proc` synthesis.
3. The user-space `binderd` rewrite over `kqueue` and `shm_open`, then the
   guest `/dev/binder` front end.
4. `ashmem` and gralloc memory sharing.
5. HAL stubs for graphics, audio, input and networking.
6. Firmware extraction and init/rootfs assembly for each import format.

None of those are represented as complete in this branch.

## Reproduce the verified tests

```sh
./scripts/build-aemu-ios.sh macos
build/aemu-macos/out/aemu_test native/ios_linux_abi/tests/hello_arm.elf
```

Expected tail:

```text
phase-0: JIT and interpreter passed twice
phase-1: sandboxed openat/read/write passed twice
phase-2: binder message-boundary transport passed
```

## Milestone registry (Settings > Engine status)

`EngineStatusRegistry` in `AEmulatorCore` is the source of truth for Settings >
Engine status and the diagnostics report. A milestone is marked `proven` only
when its named test or CI job exists. A blocked milestone is never hidden behind
a boot frame from the full-system path.

| Milestone | State | Evidence or blocker |
| --- | --- | --- |
| M0 ELF loader, sandboxed I/O, binder transport | proven | `AEmulatorCoreTests` and `native/ios_linux_abi/tests` |
| M1 process model and full syscall surface | blocked | One ELF, fixed 16 MiB window, no fork/exec/wait4/clone, no signals |
| M2 dynamic linker and relocations | blocked | Only `PT_LOAD`; no `PT_INTERP`, `PT_DYNAMIC`, REL/RELA or TLS |
| M3 bionic and Android native runtime | blocked | No bionic ABI shim, pthread/TLS or property area |
| M4 Android init and property service | blocked | User-mode path does not run the ROM init parser |
| M5 binder userspace and servicemanager | blocked | Transport tested; driver semantics and service managers missing |
| M6 HAL bridges | blocked | Only a framebuffer present callback exists |
| M7 firmware-to-userland pipeline parity | blocked | Importer is full-system only |

Selecting "User-mode engine (experimental)" reports the current blocked
milestone and does not start QEMU. Selecting "Full-system QEMU" is the only path
that can boot an imported ROM today.

### Next milestone

M1 starts with a real process table:

1. `fork` copies the guest address space and file-descriptor table.
2. `execve` loads a static ELF from the sandbox and replaces the image.
3. `wait4` reaps children and returns the raw wait status.
4. `clone` with `CLONE_VM` maps to a guest thread with a shared address space.
5. Guest signal delivery and `rt_sigaction`/`rt_sigprocmask`.

Each step needs a public-fixture binary and a macOS CI test before it is marked
proven. ROM files are never committed.
