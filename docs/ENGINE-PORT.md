# Engine port to iOS: what upstream ships, and what must be rewritten

This document is grounded in the upstream tree at tag `v0.0.0.3.19`
(`somerandomusernam2/AEmulator-Plus`). It exists to stop the iOS port from
pretending that the Android engine binaries can be recompiled or loaded as-is.

## 1. Verified: the shipped engine is Android/Linux host code

| File | Container | Machine | Links |
| --- | --- | --- | --- |
| `jniLibs/arm64-v8a/libqemu_arm.so` | ELF64 `DYN` | AArch64 | static (Linux-user QEMU) |
| `jniLibs/arm64-v8a/libaemu64_37.so` | ELF64 `EXEC` | AArch64 | `libc.so`, `libdl.so`, `libm.so` (bionic) |
| `jniLibs/arm64-v8a/libbinderd64_37.so` | ELF64 `EXEC` | AArch64 | bionic |
| `jniLibs/arm64-v8a/libaemugl.so` | ELF64 `DYN` | AArch64 | `libEGL.so`, `libandroid.so`, `libc.so`, `liblog.so` |

`tools/qemu-zig/README.md` states the translators are built with
`zig cc -target aarch64-linux-musl` as **static, non-PIE executables** so that
Android can `exec` them from `nativeLibraryDir`. `GuestRunner.kt` confirms the
model: it builds a command line of the form
`dhdrun <props> 30 qemu-arm -L <root> ...` and calls `exec`.

None of these are Mach-O. iOS cannot `dlopen` an ELF file and cannot `exec` a
bundled binary, so no amount of Xcode configuration makes these artifacts run.

## 2. Component-by-component status on iOS

| Upstream component | Role | iOS reality |
| --- | --- | --- |
| `libqemu_*` user-mode translators | Translate 32-bit ARM/x86 guest code | `linux-user` assumes a Linux host (syscalls, signals, `/proc`, ELF loader). iOS is Darwin. Needs a new host layer or full-system QEMU. |
| `libaemu64_*` (engine `N64`) | Run ARM64 guest processes natively | Android `EXEC` linking bionic. iOS uses Mach-O + libSystem. A native rehost needs an ELF loader, syscall interception, and executable mappings. |
| `libbinderd64_*` | User-space binder daemon | The wire protocol can be reimplemented, but the guest libraries on the other end are bionic ELF. |
| `native/grallocwrap`, `hwcomposer`, `audiohal`, `radiohal`, `camerahal`, `sensorshal` | Android HAL ABI | No binder/ashmem/gralloc/HWC on iOS. Replace with Metal, CoreAudio, UIKit, Network.framework. |
| `native/glbridge` + `libaemugl.so` | Guest `libGLES_aemu.so` ↔ host EGL | Guest side is Android ELF; host side is Android EGL. iOS needs ANGLE/Metal and a new transport (or virtio-gpu inside a VM). |
| `native/vkbridge` + `libaemuvk.so` | Guest Vulkan 1.0 → host Vulkan | Guest side is Android ELF; host side is Android `libvulkan.so`. MoltenVK could replace the host side; the guest side still needs a VM or a rehost. |
| Guest tree, `init`, zygote, properties, sockets | Android userland | Requires a Linux/Android kernel (full-system VM) or a full syscall emulation layer. |

The iOS app already has the right *boundary*: `EmulatorEngine.start(rom:)` in
`AEmulatorCore`. The problem is behind the boundary, not in the UI.

## 3. Two architectures that can actually work

### A. Full-system QEMU (recommended)

Boot a real kernel and Android userland inside a VM:

- QEMU system emulation with TCG (interpreter; **no JIT required**).
- `virtio-gpu` (or a custom framebuffer), `virtio-input`, `virtio-sound`,
  `virtio-net`.
- iOS host: Metal/ANGLE for display, UIKit for touch, CoreAudio for sound,
  Network.framework for networking.

Why this is the realistic path:

- It does not depend on Android bionic or Android kernel interfaces on the host.
- JIT-less operation is possible, which matters for App Store distribution
  (UTM SE demonstrates a JIT-less QEMU on iOS).
- It can boot unmodified firmware images.

Costs:

- Slow without JIT.
- GPU acceleration is limited; software rendering is the safe baseline.
- Not every ROM will boot; the guest kernel/device model must match.
- Large native effort: QEMU build for iOS, VM device model, display/input/audio
  plumbing.

### B. User-mode rehost with JIT (sideload only)

Recreate upstream's hybrid engine on iOS:

- Custom ELF loader + syscall shim + bionic compatibility layer.
- JIT entitlement / debugger-attached JIT for translated code.
- No App Store distribution.

This is closest to upstream, but it is a research project and still a rewrite.
It should not be the first path.

## 4. What "every ROM must run" means

Upstream's own catalog carries a per-ROM boot status (`works`, `boots with
issues`, `does not boot`). "Every ROM boots" is not true of the Android app
either; the XDA index is specifically the subset known to boot on particular
devices.

On iOS the compatible set will be smaller. The honest milestone is:

1. QEMU system builds for iOS and boots a minimal Linux kernel to a serial log.
2. One known Android-x86 4.4 ISO boots to a framebuffer with touch input.
3. One known ARM firmware boots under TCG.
4. Then expand coverage, one tested ROM at a time.

No boot screen or progress bar will be shown until step 1 is real.

## 5. Immediate next steps

1. Choose A or B. A is recommended.
2. For A: add an iOS QEMU-system build (arm64) and a serial-console harness in
   CI; that is the first executable milestone.
3. For B: decide distribution first (sideload + JIT entitlement), because the
   design depends on it.
4. Keep the catalog, gallery, downloads, and theme editor as they are; they do
   not depend on the engine choice.

## 6. Non-goals

- Loading the Android `.so` binaries on iOS.
- Faking boot state or boot progress.
- App Store distribution with JIT.
- Claiming "all 399 ROMs boot" before a single one does.
