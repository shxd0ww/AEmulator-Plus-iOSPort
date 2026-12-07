# Compatibility gate status

A gate is PASSED only with a framebuffer PNG of the launcher, serial/logcat
showing `sys.boot_completed=1`, and a CI run ID. Otherwise it is UNVERIFIED.
Fixtures never count as OEM ROM results.

| Gate | Status | Evidence |
|---|---|---|
| 1. Real kernel boots | IN PROGRESS | `compat-gate1.yml`; Linux 6.1 arm64 + compat fragment + static initramfs + QEMU virt. |
| 2. Image pipeline | IN PROGRESS | Sparse->raw, system.new.dat and LP super splitting have unit tests; gate2 mounts ext4/erofs/f2fs/sparse. |
| 3. First-stage ramdisk | UNVERIFIED | Real Android first-stage init is not assembled. |
| 4. Generic virtual vendor | UNVERIFIED | HALs are manifest-only; no Cuttlefish/GSI vendor image is attached. |
| 5. Supervisor executes playbook | PARTIAL | `BootSupervisorRunner` retries and persists a winner in tests; the iOS runner is not wired to it. |
| 6. OEM framework tolerance | UNVERIFIED | Synthetic OEM-trap fixture only. |
| 7. Unsigned iOS IPA | PASS | `ios-build.yml` run `47731604019` succeeded; artifact `AEmulator-unsigned-ipa` contains `Payload/AEmulator.app/AEmulator` and `Info.plist`; sideload with AltStore, SideStore or Sideloadly. |
| 8. Legacy/non-Treble | IN PROGRESS | CM7 ace imports and reaches servicemanager/zygote/SurfaceFlinger. The virtio-gpu fbdev now publishes `smem_len` after `fill_var`, so `fb0` mmap succeeds and `FramebufferNativeWindow` no longer reports `w=0, h=0`; SurfaceFlinger completes EGL init and starts posting. SystemServer gets past `ActivityManagerService` after legacy OOM `ro.*_ADJ`/`ro.*_MEM` properties are seeded. Launcher capture is still blocked by slow first-boot dexopt/package scan and a mediaserver segfault. |
| 9. Real OEM ROMs | UNVERIFIED | `rom-matrix.yml` is wired; hashes for the full 401-entry manifest and the R2/B2 store still need to be filled. |

## Real-ROM matrix (generated)

`rom-matrix.yml` writes the per-ROM/per-category table from result JSON to the
`rom-report` artifact (`STATUS.md` inside the artifact). No row is claimed as a
launcher result without a captured classified frame and `sys.boot_completed=1`
or a launcher activity.

## Fixture evidence (does not count toward the goal)

- Android-x86 4.4: CI run `47578991772`, artifact `15957791459`; setup wizard,
  not the launcher; no `sys.boot_completed=1`.
- AArch64 virtio-gpu: CI run `47578991772`, artifact `15956893548`; Alpine
  Linux, not Android.

## Local Novara evidence (Dec 2026)

- Public `Novara_OS_p500.zip` (`sha256 414d34ab…4c2b`, 98,412,760 bytes) was
  fetched and prepared with `GenericBootTool`.
- Baseline and `software-gralloc` runs reached servicemanager, zygote and
  SurfaceFlinger. Captured frames were kernel text, not a UI; the Python
  classifier now rejects them. The classified cause is `zygote-died` (page
  fault at `0x00000008`), not "Android graphics not started".
- No launcher frame has been captured yet.

## Local CM7 evidence (Dec 2026)

- `cm-7-20130301-NIGHTLY-ace.zip` (`sha256 d869ce8c…e5fc`, 93,936,851 bytes)
  previously crashed `GenericBootTool` while building `/system` because the
  ext2 directory record at byte 4092 wrote past the 4096-byte block.
- After the `SystemImageBuilder` fix, import succeeds and QEMU boots CM7:
  servicemanager, zygote and SurfaceFlinger stay alive for 60+ s.
- Root cause of the blank framebuffer was `fix.smem_len == 0`: the fbdev
  driver set it before `drm_fb_helper_fill_var()` populated `var.yres`, so
  generic `fb_mmap()` rejected every gralloc mmap with `EINVAL`. The kernel
  patch now sets `smem_len` after `fill_var`. `gralloc.default.so` logs the
  full 640x480 geometry, `fb0` mmap succeeds, and SurfaceFlinger reaches EGL
  init without the `fb buffer allocation failed w=0, h=0` error.
- Legacy Android also needs the OOM class properties normally written by the
  ROM's own `init.rc`. The generic init policy now seeds `ro.*_ADJ` and
  `ro.*_MEM`, which lets `ActivityManagerService` initialize instead of
  throwing `NumberFormatException: unable to parse '' as integer`.
- Remaining gap: the first boot spends several minutes in dexopt, and
  mediaserver segfaults, so the proof still reports
  `status=failed, stage=surfaceflinger, cause=native-services-segfault` with no
  launcher frame. SurfaceFlinger itself is alive and posting.
