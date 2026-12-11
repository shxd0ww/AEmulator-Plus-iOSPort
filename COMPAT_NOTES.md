# Universal ROM boot adapter: audit and gate status

This file is the working record for the full-system compatibility layer. It is
deliberately conservative: a ROM is only listed as booting after a supervisor
run captured both a home frame and `sys.boot_completed=1`.

## Stage 0: upstream AEmulator audit

### What upstream actually is

Upstream `somerandomusernam2/AEmulator-Plus` is a **patched QEMU linux-user**
engine, not a full-system machine emulator:

- `GuestRunner.cmdline()` runs `qemu-arm -L <root> -0 <argv0> <host-program>`.
  The 64-bit engine (`libaemu64_<api>`) starts `qemu-arm`/`qemu-i386`/
  `qemu-x86_64` per guest ELF; it does not call `qemu-system-*`.
- `Engine.kt` has `libqemu_gb.so`, `libqemu_kk.so`, `libqemu_arm.so`,
  `libqemu_i386.so`, `libqemu_x86_64.so`; `GuestArch.kt` chooses the
  translator by ELF machine. There is no `-machine`, `-kernel`, `-initrd`,
  virtio device or guest kernel in the launch path.
- The guest tree is a **host directory** (`paths.root`). Patches 0004, 0015,
  0031, 0059, 0063, 0067, 0068 and 0075 make QEMU translate guest paths into
  that tree and hide host paths.
- A guest `/init` is run under QEMU, and `guest_fwinit.c` (patches 0075-0089)
  impersonates the kernel pieces init expects: `/proc/cmdline`, `/dev`
  nodes, property service sockets, SELinux transactions, reboot, kmsg.
- `binderd` is a host daemon, not a kernel driver: patch 0006 plus
  `libbinderd_kk.so`/`libbinderd64_<api>.so` and `BinderProtocol.kt`.
- Graphics is a host GL bridge (`glserverd`, `native/glsplit`, `guestshim`),
  with framebuffer patches 0096/0097 and `tools/patch_qemu_fb_yres.py`.
- Audio/camera/sensors/gralloc/HWC are native guest HALs/shims under
  `native/audiohal`, `native/camerahal`, `native/sensorhal`,
  `native/hwcomposer`, `native/gralloc*`, `native/guestshim`.
- Importer and service planning live in `TreeFixer.kt`, `InitPlan.kt`,
  `GuestImage.kt`, `RecoveryImage.kt`, `SystemLayout.kt`,
  `BootPartitionImport.kt`. They parse the firmware's `init.rc`/fstab and
  build a start plan; they do not build a kernel or a boot ramdisk.

### The 102 QEMU patches

The patch directory has exactly 102 files (`0001`-`0104`, with `0053` and
`0092` absent). They group as follows:

| Group | Examples | What it adds |
|---|---|---|
| Guest root and path isolation | 0004, 0015, 0031, 0059, 0063, 0067, 0068, 0075 | Guest absolute paths resolve inside the imported tree; host paths are hidden; `/dev` is the tree's `/dev`. |
| Guest identity and credentials | 0008, 0010, 0017, 0022, 0025, 0028, 0040, 0079 | Root/uid/gid, ownership and credential answers match an Android kernel. |
| Binder | 0006 | Guest `/dev/binder` and binder transactions are answered by the host daemon. |
| init impersonation | 0075-0089 | `GUEST_FWINIT=1` supplies `/proc/cmdline`, mknod stubs, process names, property service, SELinuxfs, reboot and kmsg. |
| SELinux | 0084-0089 | Guest xattrs, `peersec`, netlink and transactions; permissive mode for first boot. |
| Signals, threads, TLS | 0007, 0020, 0032, 0056, 0091, 0099 | Guest TLS slot faults, thread-only model, clone/fork locking, signal frames and self-queued faults. |
| Filesystems and mounts | 0004, 0018, 0024, 0026, 0027, 0030, 0072 | Writable sysroot, statfs, forgiving mount/umount, storage paths. |
| Networking and TLS proxy | 0012, 0014, 0019, 0021, 0042-0045, 0057, 0058, 0069 | Guest UNIX/netlink paths, DNS/HTTP redirection to the host proxy, socket options. |
| Graphics/framebuffer | 0096, 0097 | Alarm device and read-only ashmem mmap; upstream also patches fb yres and uses the GL bridge. |
| TCG/x86 bring-up | 0036, 0054, 0102-0104 | Larger TB jump cache, optional TCG optimizer, x86 crash reports and sysenter emulation. |
| Diagnostics | 0035, 0037, 0038, 0049-0052, 0062, 0070, 0090 | Guest crash/stack/jump diagnostics and exit/kill logging. |

### What the modified QEMU adds beyond stock 8.2.x

Stock linux-user QEMU can run one Linux ELF. The upstream tree adds a guest
root, Android identity and binder, an init/kernel facade, SELinux facade,
Android property sockets, guest networking through the host proxy, the GL
framebuffer bridge, and x86 sysenter compatibility. It does **not** add
machine models, device models, a guest kernel, virtio, GIC, UEFI or a
bootloader.

### Deviation for this iOS fork

The requested full-system design cannot reuse the linux-user patch set as-is:
linux-user runs on the host kernel and has no `-machine`/`-kernel`/virtio
devices. This fork therefore has two paths:

1. **Legacy/compat path**: the existing QEMU system runner (x86_64 and
   aarch64 frameworks) with direct `-kernel`/`-initrd` boot, VNC/QMP display,
   serial logs and virtio profiles. This is the path the new adapter targets.
2. **Upstream ideas retained**: the read-only importer, property and init.rc
   parsing, service pruning, guest-root isolation, permissive SELinux first
   boot, software rendering first, and the HAL-shim manifest.

Every deviation is because linux-user has no virtual hardware layer to tune.
The full-system path is the only one that can present virtio-gpu/input/net and
a guest kernel to an OEM userspace.

## Gate status

| Gate | Status | Evidence / blocker |
|---|---|---|
| 0. Upstream audit | **PASSED (read-only)** | This document; 102 patches counted; launch path in `GuestRunner.kt` is linux-user. |
| 1. Profiles | **PASSED for data/selection** | `profiles.json`, `HardwareProfileStore`, selector tests. Not yet exercised on an iOS device. |
| 2. Kernel set | **PARTIAL** | `kernels.json`, seven config fragments, `scripts/build-compat-kernel.sh`, validator. No kernel binary is built or bundled; all entries are `build-on-demand`. |
| 3. Boot glue (ZIP/tar) | **PASSED for synthetic fixtures** | `RomInspector` + `BootGlueBuilder` tests (ZIP and gzip tar): fstab forceencrypt/verity removed, ril/camera services disabled, props and `boot.json` generated, original ZIP untouched. Real ROM boot UNVERIFIED. |
| 4. Supervisor | **PASSED for classifiers** | `BootLogClassifier`/`BootPlaybook` tests for panic, display inactive, init loop, success. Retry loop is not wired to a real launch yet. |
| 5. iOS display/input/audio | **PARTIAL / UNVERIFIED** | VNC attach + serial panel from the previous gate; `/dev/fb0` headless test. Virtio-input/audio and on-device frame UNVERIFIED. |
| 6. Compat DB/report | **PARTIAL** | `CompatProfileStore` round-trip test; no real ROM records. |
| 7. CI proof | **PARTIAL** | Core tests + synthetic OEM fixture; existing Android-x86 QMP smoke is independent evidence of QEMU display, not of this adapter. |
| 8. Legal/safety | **PASSED by design** | No ROM/blob redistribution; inspector is read-only; adapter writes only to a sandbox directory. |

## Synthetic OEM trap fixture

`Tests/AEmulatorCoreTests/Fixtures/oem-trap.zip` is generated from open test
data, not a vendor ROM. It contains:

- Samsung brand/model props and SDK 34, arm64 ABI
- a Treble vendor property and a `vendor/build.prop`
- `fstab.qcom` with `verify` and `forceencrypt=ice`
- `init.rc` with `ril-daemon`, `surfaceflinger`, and a camera provider
- a minimal `boot.img` header

The adapter test proves it removes the disallowed fstab lines, disables the
radio and camera services while keeping SurfaceFlinger, and writes `boot.json`,
`fstab.aemu`, `init.aemu.rc`, `props.aemu` and `qemu.args`.

## What is still UNVERIFIED

- Any real OEM ROM (Samsung One UI/TouchWiz, MIUI/HyperOS, EMUI, ColorOS,
  Funtouch, OxygenOS, Moto, Sense, Xperia, LG, Nokia, Pixel/GSI) booting.
- Any aarch64 Android guest through the full-system profile.
- The kernel build matrix; no kernel has been compiled by this repository.
- Virtio-input/audio and the iOS Metal/VNC display on a physical device.
- Dynamic super.img splitting, sparse-to-raw conversion and erofs/f2fs
  read-only serving.
- Loadable HAL shims; the current output is a manifest, not libraries.
- Retry/playbook execution; the classifier and ranked fixes are tested, but
  the app does not yet relaunch automatically with each fix.

## Top blockers

1. **No redistributable Android kernel/GSI has been booted through this
   adapter.** The data and glue exist; the boot proof does not.
2. **No loadable virtual vendor HALs.** SurfaceFlinger/zygote cannot be
   expected to reach home without gralloc/HWC/audio/input shims.
3. **Dynamic/vendor image conversion.** super.img splitting and
   sparse/erofs/f2fs handling are not implemented; most modern OEM ROMs use
   them.

## CI evidence (2026-12-05)

- iOS build: runs `47578991794` and `47578997838` — both **success**.
  Unsigned IPA artifact `15957706531` (59,652,196 bytes). The signed job was
  **skipped** because the signing secrets/variable are not configured; no
  signed IPA is claimed.
- QEMU probe: run `47578991772` — **success**; all eight jobs passed,
  including `AArch64 virtio-gpu profile (Linux, TCG)` and
  `QMP Android-x86 display (Linux, TCG)`.
- AArch64 profile screenshot artifact `15956893548`: the guest log shows
  `virtio_gpu`, `drm`, `virtio_input`, `qemu-xhci` and `usb-tablet`; this is
  Alpine Linux, **not Android**. It proves the aarch64 machine/device profile
  and framebuffer path, not a ROM boot.
- Android-x86 artifact `15957791459`: the captured frame is the Android 4.4
  **setup wizard**, not the home screen. `sys.boot_completed=1` was not
  observed, so this is not a home-boot claim.
- Compat fixture bundle artifact `15956844506`: generated from the synthetic
  OEM ZIP by `CompatFixtureTool`; `boot.json` selects
  `android-aarch64-virt` + `gki-5.15`, disables `ril-daemon` and
  `vendor.camera-provider`, and writes `fstab.aemu`, `init.aemu.rc`,
  `props.aemu`, `qemu.args`, `data.img`.

The correct summary is: the adapter and profile code are CI-tested; no real
ROM has been shown booting to home through it.
