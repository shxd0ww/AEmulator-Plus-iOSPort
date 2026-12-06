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
- A signed IPA. `build-signed-ipa` is skipped without the Apple signing
  secrets (`BUILD_CERTIFICATE_BASE64`, `PROVISIONING_PROFILE_BASE64`,
  `APPLE_TEAM_ID`, `BUNDLE_ID`). The produced artifact is unsigned; AltStore,
  SideStore or Sideloadly can sign it on install.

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
