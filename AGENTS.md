# AGENTS.md

## What this repo is

iOS port of AEmulator Plus (`app.aemu.plus`, GPL-3.0), an Android app that boots
Android firmware with a patched QEMU engine. Upstream:
`https://github.com/somerandomusernam2/AEmulator-Plus` (fork chain:
AEmulator-Plus -> drel4/AEmulator-Sunset -> uxazu/AEmulator).

**An APK cannot be converted to an IPA.** The port is a re-implementation. Read
`docs/PORT-TO-IOS.md` before proposing engine work.

## Layout

- `docs/PORT-TO-IOS.md` — feasibility, constraints, roadmap, decisions.
- `ios/AEmulatorCore/` — Foundation-only Swift package (portable logic, tested).
- `ios/AEmulatorApp/` — SwiftUI shell (macOS/Xcode only).
- `ios/project.yml` — XcodeGen spec.

## Build / test

Core package (works on Linux):

```sh
swift test --package-path ios/AEmulatorCore
```

SwiftUI app (macOS only):

```sh
brew install xcodegen && cd ios && xcodegen generate
xcodebuild -project AEmulator.xcodeproj -scheme AEmulator \
  -destination 'platform=iOS Simulator,name=iPhone 15' CODE_SIGNING_ALLOWED=NO test
```

## Constraints to keep in mind

- CI produces only an unsigned IPA (`AEmulator-unsigned.ipa`) for AltStore,
  SideStore or Sideloadly. The workflow has no signing secrets or signed job.
- App Store forbids JIT; QEMU is interpreter-only there. Sideload enables JIT.
- The native core depends on Android kernel facilities (binder, ashmem, HALs);
  these have no iOS equivalent and must be re-architected.
- Renderer is user-selectable: ANGLE (Metal) or ANGLE (OpenGL). Metal is default.
- Stay GPL-3.0; publish corresponding source for any distributed build.

## Display proof (do not trust non-black pixel counts)

QEMU's placeholder surface ("Guest has not initialized the display (yet).") has
more than 1000 non-black pixels, so the old `nonblack > 1000` gate reported
success without a guest frame. Use the classifier-backed probe instead:

```sh
scripts/display-proof.sh negative       # must fail the run
scripts/display-proof.sh control-x86    # must produce a valid frame
scripts/display-proof.sh android        # Android-x86 setup screen, not home
```

Evidence and the honest acceptance table are in `docs/DISPLAY-PROOF.md` and
`docs/evidence/display/`. Android-x86 reaches its setup wizard; a phone-brand
ROM reaching its own home screen remains unverified.

## Generic ARM32 imported-ROM path

- Build the kernel and Alpine probe with `scripts/build-arm32-virt-kernel.sh`.
  It uses the AOSP `android12-5.10-lts` source, `multi_v7_defconfig`, and
  `compat/kernel-configs/arm32-5.10.config`.
- The imported ZIP path is: `RecoveryZip.prepare` extracts the vendor init and
  converts `system/` to `system.img`; `GenericBootRamdisk` combines the vendor
  init with `aemu-init`; QEMU boots `vmlinuz-arm32` (never the vendor kernel).
- `aemu-init` mounts the ext4 system image, creates Android IDs and `/data`,
  `/cache`, `/dev/socket`, then execs the vendor init.
- Keep `ios/AEmulatorApp/Resources/boot/init.rc` free of `mkdir`/`chown`/
  `mount` commands. Old vendor init binaries crash while parsing those; the
  C init does that work before exec instead.
- Current evidence: `docs/evidence/display/REPORT.md`. Alpine ARM32 scanout is
  proven. A Novara 2.3 ROM reaches `aemu-init: stage=exec-android-init` and
  starts its services, but vendor services SIGSEGV on 5.10; home screen is not
  yet verified.

## ARM32 SurfaceFlinger / gralloc on iOS (Dec 2026)

- iOS has no Android pmem allocator. `gralloc.msm7x30` fails with
  `couldn't open pmem`, `FramebufferNativeWindow` gets a null buffer, and
  SurfaceFlinger SIGSEGVs before it registers its binder service. The boot
  pipeline now always installs the generic `gralloc.default` module by keeping
  `ro.hardware=goldfish` in the generated `default.prop` and dropping the ROM's
  own `default.prop` (it would select the vendor module again).
- Old Android init mounts tmpfs over `/dev` after the first-stage init has
  created `/dev/log/*` FIFOs. Start SurfaceFlinger, zygote and bootanim from a
  property trigger (`aemu.display.ready=1`) set by `aemu-init` after the tmpfs
  mount, otherwise zygote opens the old log FIFO and blocks when it fills.
- `aemu-init` must create `/data` and `/cache` mount points *before* calling
  `mount(2)`; otherwise the persistent ext4 images silently fail to mount and
  Dalvik re-verifies every framework class on every boot.
- `/cache/dalvik-cache` is bind-mounted onto `/data/dalvik-cache` to reuse the
  dexopt cache created by the ROM installer. Dalvik still re-verifies classes
  under TCG; native iOS runs are much faster.
- Under QEMU TCG, clearing the framebuffer through mmap is extremely slow
  (~14 KB/s at 1280x800). This is a host-emulation artifact, not a guest bug;
  use a smaller `video=` size for CI proof runs.

## Novara native-service SIGSEGV root cause (Dec 2026)

- Android 7 and older bionic opens `/dev/__properties__` as a regular file and
  `ftruncate()`s/mmap()s it. Android 8+ init expects a directory. A stale
  `aemu-init` created both `/dev/__properties__` and `/dev/properties` as
  directories, so old `servicemanager`, `vold`, `netd`, `zygote` and
  `surfaceflinger` exited with SIGSEGV and init rebooted to recovery.
- `native/arm32_init/aemu_init.c` now calls `prepare_property_area()` after
  mounting `/system`. It reads `ro.build.version.sdk`: SDK <= 25 creates a
  128 KiB regular file, SDK >= 26 leaves the directory to init. Rebuild
  `ios/QemuProbe/Resources/aemu-init` with `scripts/build-arm32-probe.sh`.
- `scripts/armv7-rom-boot-gate.sh` boots a caller-supplied CWM/TWRP ZIP and
  fails on `status = 0000000b`, a wrong property-area type, or a missing
  `AEMU: alive ... servicemanager=up`.
- The generic ARM32 cmdline now carries `print-fatal-signals=1 user_debug=31`;
  the app parses `Fatal signal`, `fault addr`, `pc`/`lr` and init restart
  batches in `LegacyABI.swift` / `BootFailureDiagnostics.swift`.

## Real-ROM matrix and no-skip CI (Dec 2026)

- `ci/roms.manifest.json` is the only ROM list CI trusts: one entry per
  `ios/AEmulatorApp/Resources/rom-catalog.json` ROM plus `legacy-novara-os-p500`
  and `legacy-htc-desire-hd-cm7`. It stores metadata only, never binaries.
- `.github/workflows/rom-matrix.yml` boots **every** manifest ROM on every push,
  pull request, nightly and dispatch run. It uses `[self-hosted, aemu-roms]`
  because the full manifest needs the local ROM store and more disk than a
  hosted runner provides. The matrix is sharded 12 ways per category.
- No `continue-on-error`, `|| true`, `if: vars.X != ''`, or missing-ROM skip is
  allowed. `scripts/rom_matrix.py gate` and `scripts/ci_gate_integrity.py`
  compare result count with the plan and fail on missing, skipped, cancelled or
  regressed results.
- `scripts/fetch-rom.sh` resolves `public`, `store` (R2/B2) or `local` sources,
  verifies sha256/size, decompresses zstd/xz/gzip/lz4 and extracts 7z on the
  fly, and deletes the working ROM after the proof. The runner needs `zstd`,
  `xz-utils`, `lz4` and `p7zip-full`. `scripts/prepare-rom-store.sh` builds the
  store.
- `scripts/rom_boot_proof.py` records every stage and captures a PNG every 15 s.
  It removes `console=tty0` from the proof cmdline so kernel printk cannot paint
  over a real SurfaceFlinger frame; ttyAMA0 still captures the serial evidence.
  A pass needs `sys.boot_completed=1` or a launcher activity, plus a classified
  real UI frame. Kernel text consoles, placeholders and low-information frames
  do not count.
- Failures are classified (`zygote-died`, `surfaceflinger-died`,
  `gralloc-hwc-egl-init-failure`, etc.) in `BootFailureAnalyzer` and
  `rom_boot_proof.py`. The generic "Android graphics not started" label is
  gone.
- `GraphicsBringupStage` is the shared ladder: software gralloc, HWC off,
  RGB565/RGBA8888/BGRA, lower resolution, more RAM, JIT off, ARMv6 sysctls,
  alternate kernel/CPU. The app retries it automatically; CI records each step.
- Update hashes with `scripts/update-rom-manifest.py`; validate with
  `scripts/validate-rom-manifest.py --mode all`. A null hash is a red job.
- `SystemImageBuilder` closes the previous ext2 directory record before
  spilling to a new block. The old code wrote padding at the start of the
  *next* record, which is out of range when the record starts at byte 4092;
  CM7's 1000-entry `/system/xbin` hit that and crashed the import tool. A
  400-entry regression test now covers it.

## CM7 ARM32 graphics blocker (Dec 2026)

- CM7 `ace` reaches servicemanager, zygote and SurfaceFlinger, but SF dies in
  `DisplayHardware::init`. The guest framebuffer stays blank, so this is a
  guest-side draw failure, not a VNC flush problem.
- `aemu-init` now creates `/dev/block/vd*` and `/dev/input/event*` from sysfs,
  sets PATH before evidence shells, and overlays the ROM's `gralloc.default.so`
  as the `gralloc` HAL for `virtio`/`drm` framebuffers. The overlay is generic:
  it preserves every other HAL and does not use a ROM-specific name.
- The `w=0, h=0` failure was `fix.smem_len == 0`: `virtio_gpu_fb.c` set
  `smem_len` before `drm_fb_helper_fill_var()` populated `var.yres`, so generic
  `fb_mmap()` rejected gralloc's mmap with `EINVAL`. The kernel patch now sets
  `smem_len` after `fill_var`; `gralloc.default` logs the real geometry, fb0
  mmap succeeds, and SurfaceFlinger completes EGL init. Keep this ordering in
  `scripts/patch-arm32-fbdev.py`.
- Legacy `ActivityManagerService` requires the OOM class properties normally
  written by the ROM's `init.rc` (`ro.*_ADJ`, `ro.*_MEM`). The generic
  `ios/AEmulatorApp/Resources/boot/init.rc` now seeds them; without them CM7
  throws `NumberFormatException: unable to parse '' as integer`.
- Remaining CM7 gap is not graphics: first-boot dexopt/package scan is slow,
  and mediaserver SIGSEGVs. SurfaceFlinger stays alive and posts.
- Proof command:
  `python3 scripts/rom_boot_proof.py --prepared <prepared.json> --rom <cm7.zip> --work /tmp/aemu-cm7/proof --timeout 60 --expected boots-to-launcher`.
  A green result needs `guest_framebuffer_verdict != guest-framebuffer-blank`
  and `guest_valid_frame_count > 0`, plus `sys.boot_completed=1` or a launcher.

## CM7 ARM32 boot sequencing fixes (Dec 2026)

- `SurfaceFlinger::onFirstRef()` blocks in `mReadyToRunBarrier.wait()`. The
  generic runtime patch in `aemu_init.c` detects the `Barrier::wait` call site
  and skips it; without the skip SF never publishes `SurfaceFlinger` and
  `system_server` later dies dereferencing a null `ComposerService`.
- `init.rc` now starts `surfaceflinger` on `aemu.display.ready2`, and starts
  `zygote`/`bootanim` only on `aemu.display.ready3`. `aemu-init` sets ready3
  after `service check SurfaceFlinger` succeeds plus an 8 s settle delay. This
  removes the race where system_server asked for the composer before SF had
  registered.
- Do not run `dumpsys SurfaceFlinger` during bring-up evidence: CM7's
  `SurfaceFlinger::dump` calls `DisplayHardwareBase::setCanDraw` with a null
  display hardware and SIGSEGVs SF. The diagnostic is disabled in
  `aemu_init.c`; use `service list`/`ps` instead.
- The first-boot data image was 64 MB and filled during dexopt
  (`No space left on device`, dexopt flock stalls). `makeDataImage` now builds
  512 MB. This is generic for any ROM with a normal system partition.
- `system_init.startsurfaceflinger=0` is written whenever the generated
  `init.rc` defines the `surfaceflinger` service, preventing system_server from
  instantiating a second SF instance.
