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
| 7. On-device iOS runtime | UNVERIFIED | No iPhone/device-farm run. |
| 8. Legacy/non-Treble | IN PROGRESS | CM7 ace now imports (the ext2 directory-record crash is fixed), reaches servicemanager/zygote/SurfaceFlinger and keeps them alive for 60 s under QEMU TCG. No launcher frame yet: SurfaceFlinger hangs in graphics init. Novara still faults in zygote. |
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
  `gralloc.default.so` against `virtiodrmfb` (1280x800, 32 bpp), then stops
  before registering `SurfaceFlinger`; zygote waits for the service. Captured
  frames are blank/uniform, never a launcher. This is the next blocker.
