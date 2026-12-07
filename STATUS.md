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
| 8. Legacy/non-Treble | IN PROGRESS | CM7 ace imports and reaches servicemanager/zygote/SurfaceFlinger. SurfaceFlinger opens `gralloc.default.so` against `virtiodrmfb` but `FramebufferNativeWindow` reports `fb buffer 0 allocation failed w=0, h=0, err=Out of memory` and then faults at `0x0`; the guest framebuffer stays blank. Novara still faults in zygote. |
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
- SurfaceFlinger logs `Initializing graphics H/W...`, loads
  `gralloc.default.so` against `virtiodrmfb` (1280x800, 32 bpp), then reports
  `FramebufferNativeWindow: fb buffer 0 allocation failed w=0, h=0, err=Out of memory`
  and `fb buffer 1 allocation failed` before faulting at `0x0`. The guest
  framebuffer stays blank, so this is a real SurfaceFlinger/gralloc failure,
  not a VNC flush problem.
- Verdict **B**: the guest never draws a launcher frame. The proof result is
  `status=failed, stage=surfaceflinger, cause=surfaceflinger-died,
  guest_framebuffer_verdict=guest-framebuffer-blank, guest_valid_frame_count=0`.
- Generic fixes attempted without a per-ROM hack: expose only the visible
  `smem_len`, create `/dev/block/vd*` and `/dev/input/event*`, and overlay the
  ROM's `gralloc.default.so` for `virtio`/`drm` framebuffers. The next target
  is the zero `fb_context` geometry that produces the `w=0, h=0` allocation.
