# Compatibility gate status

A gate is PASSED only with a framebuffer PNG of the launcher, serial/logcat
showing `sys.boot_completed=1`, and a CI run ID. Otherwise it is UNVERIFIED.
Fixtures never count as OEM ROM results.

| Gate | Status | Evidence |
|---|---|---|
| 1. Real kernel boots | IN PROGRESS | `compat-gate1.yml` run `47580306063`: Linux 6.1 arm64 + compat fragment + static initramfs + QEMU virt; artifact `compat-gate1-kernel`. |
| 2. Image pipeline | IN PROGRESS | Sparse->raw, system.new.dat, and LP super splitting have unit tests; `gate2-image-mount` job mounts ext4/erofs/f2fs/sparse. payload.bin, brotli and qcow2 app wiring remain. |
| 3. First-stage ramdisk | UNVERIFIED | Boot-glue metadata exists; real Android first-stage init is not assembled. |
| 4. Generic virtual vendor | UNVERIFIED | HALs are manifest-only; no AOSP Cuttlefish/GSI vendor image is attached. |
| 5. Supervisor executes playbook | PARTIAL | `BootSupervisorRunner` retries, applies fixes, rejects wrong identity and persists a winner in tests; the iOS runner is not wired to it. |
| 6. OEM framework tolerance | UNVERIFIED | Synthetic OEM-trap fixture only. |
| 7. On-device iOS runtime | UNVERIFIED | No iPhone/device-farm run; aarch64 Linux QEMU screenshot is not an iOS device. |
| 8. Legacy/non-Treble | IN PROGRESS | ARMv7 CM7 userspace boots through zygote and SurfaceFlinger under QEMU TCG. Novara_OS native-service SIGSEGV root cause fixed: old bionic `/dev/__properties__` must be a regular file; `aemu_init` now selects file vs directory from `ro.build.version.sdk`. Regression gate: `scripts/armv7-rom-boot-gate.sh`. Home screen still unverified. |
| 9. Real OEM ROMs | UNVERIFIED | No user-supplied OEM ROM has been run. |

## Fixture evidence (does not count toward the goal)

- Android-x86 4.4: CI run `47578991772`, artifact `15957791459`; captured the
  setup wizard, not the launcher; no `sys.boot_completed=1`.
- AArch64 virtio-gpu: CI run `47578991772`, artifact `15956893548`; Alpine
  Linux, not Android.
