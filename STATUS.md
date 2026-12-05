# Compatibility gate status

A gate is PASSED only with a framebuffer PNG of the launcher, serial/logcat
showing `sys.boot_completed=1`, and a CI run ID. Otherwise it is UNVERIFIED.
Fixtures never count as OEM ROM results.

| Gate | Status | Evidence |
|---|---|---|
| 1. Real kernel boots | IN PROGRESS | `compat-gate1.yml`: builds Linux 6.1 arm64 with the compat fragment, static initramfs, QEMU virt; artifact `compat-gate1-kernel`. |
| 2. Image pipeline | UNVERIFIED | Sparse expansion exists; super/payload/dat parsers and mount proof are not complete. |
| 3. First-stage ramdisk | UNVERIFIED | Boot-glue metadata exists; real Android first-stage init is not assembled. |
| 4. Generic virtual vendor | UNVERIFIED | HALs are manifest-only; no AOSP Cuttlefish/GSI vendor image is attached. |
| 5. Supervisor executes playbook | UNVERIFIED | Classifiers/playbook are tested; relaunch loop is not wired. |
| 6. OEM framework tolerance | UNVERIFIED | Synthetic OEM-trap fixture only. |
| 7. On-device iOS runtime | UNVERIFIED | No iPhone/device-farm run; aarch64 Linux QEMU screenshot is not an iOS device. |
| 8. Legacy/non-Treble | UNVERIFIED | ARMv7 profile and open kernel boot exist; legacy Android userspace not booted. |
| 9. Real OEM ROMs | UNVERIFIED | No user-supplied OEM ROM has been run. |

## Fixture evidence (does not count toward the goal)

- Android-x86 4.4: CI run `47578991772`, artifact `15957791459`; captured the
  setup wizard, not the launcher; no `sys.boot_completed=1`.
- AArch64 virtio-gpu: CI run `47578991772`, artifact `15956893548`; Alpine
  Linux, not Android.
