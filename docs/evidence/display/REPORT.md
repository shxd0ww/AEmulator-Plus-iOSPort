# Imported-ROM graphics and boot evidence

## Generic ARM32 kernel display path: PASS

`ios/QemuProbe/Resources/vmlinuz-arm32` (Linux 5.10.276, ARMv7, QEMU `virt`)
booted the bundled Alpine ARMv7 initramfs with `virtio-gpu-pci`.

Serial proof:

```
alpine-probe: stage=userspace
crw------- 1 root root 29, 0 /dev/fb0
/dev/dri/card0
fb_test: 1280x800 32bpp stride=5120
fb_test: pattern written; scanout should be visible
```

QMP `screendump` produced `alpine-arm32-probe-1280x800.png` with
1,023,872 of 1,024,000 pixels non-black. This is real guest-drawn scanout,
not QEMU's "Guest has not initialized the display" placeholder.

## Imported Novara ROM through the generic kernel: PARTIAL

`Novara_OS_p500.zip` was imported with `RecoveryZipTool`. The vendor kernel
inside `boot.img` was not booted. The extracted vendor `init` was placed in
the generic initramfs, and the ZIP's `system/` tree became `system.img`.

Serial proof (`novara-arm32-generic-kernel.log`):

```
aemu-init: stage=userspace
EXT4-fs (vda): mounted filesystem without journal
aemu-init: stage=system-mounted type=ext4
aemu-init: stage=fb0-present
aemu-init: stage=exec-android-init
init: starting 'servicemanager'
init: starting 'zygote'
init: starting 'surfaceflinger'
```

The generic kernel reaches userspace, mounts the imported system image, finds
the framebuffer, and execs the ROM's own Android init. Android init starts the
ROM's core services.

**Not yet achieved:** a home screen. The old vendor services (servicemanager,
zygote, surfaceflinger, etc.) receive SIGSEGV on this 5.10 kernel, so the
launcher never appears. The screen capture remains black with console pixels.
This is a guest-userspace compatibility issue, not a display-scanout issue.

## Kernel configuration checked

`CONFIG_HIGHMEM`, `CONFIG_DEVTMPFS`, `CONFIG_DEVTMPFS_MOUNT`,
`CONFIG_VIRTIO_BLK`, `CONFIG_DRM_VIRTIO_GPU`, `CONFIG_DRM_FBDEV_EMULATION`,
`CONFIG_FB`, `CONFIG_FRAMEBUFFER_CONSOLE`, `CONFIG_ASHMEM`,
`CONFIG_ANDROID_BINDER_IPC`, `CONFIG_EXT4_FS`, `CONFIG_VIRTIO_PCI`,
`CONFIG_VIRTIO_MMIO` are enabled.

## Root cause of the native-service SIGSEGV (Novara_OS)

The failure is not the display path. The kernel reaches userspace and execs
the ROM's own init, but every native service dies immediately and init retries
the whole service batch. The exact serial evidence in
`novara-arm32-generic-kernel.log` is:

```
[   19.712148] init: starting 'servicemanager'
[   19.713656] init: starting 'vold'
[   19.720690] init: starting 'netd'
[   19.721882] init: starting 'debuggerd'
[   19.745511] init: starting 'zygote'
[   19.759529] init: starting 'media'
[   19.765322] init: starting 'surfaceflinger'
[   19.776860] init: starting 'installd'
[   24.916616] init: starting 'servicemanager'   <- second batch, 5s later
[   24.925012] init: starting 'vold'
...
[   34.583752] init: starting 'servicemanager'   <- third batch
...
[   34.876628] reboot: Restarting system with command 'recovery'
```

The user-visible `status = 0000000b` is `wait(2)`'s low byte: signal 11,
SIGSEGV. The old bundled `ios/QemuProbe/Resources/aemu-init` also contained
the string `/dev/properties`, proving it created `/dev/__properties__` (and
`/dev/properties`) as directories before devtmpfs was mounted. Android 7 and
older bionic opens `/dev/__properties__` as a regular file, ftruncate()s it
and mmap()s it. A directory makes `open()` fail with `EISDIR`; old bionic then
dereferences an uninitialised property area, so `servicemanager`, `vold`,
`netd`, `zygote` and `surfaceflinger` all SIGSEGV. Init restarts the batch
until its retry limit, then reboots to recovery.

Fixes in this tree:

- `native/arm32_init/aemu_init.c` no longer creates `/dev/__properties__`
  blindly. `prepare_property_area()` reads `ro.build.version.sdk` from the
  mounted `system/build.prop`: SDK <= 25 gets a 128 KiB regular file, SDK >= 26
  leaves the directory to Android init.
- The rebuilt `ios/QemuProbe/Resources/aemu-init` no longer contains
  `/dev/properties`; CI rebuilds it from source.
- `print-fatal-signals=1 user_debug=31` is on the generic ARM32 cmdline, so the
  next failure reports `Fatal signal 11 ... fault addr` and `pc`/`lr`.
- The extra `servicemanager` liveness probe no longer runs during normal
  boots; it was racing init's own child and making the evidence ambiguous.
- `BootCrashLoopClassifier` now detects both `waitpid ... status = 0000000b`
  and init restart batches, so the app shows "Native services crash/restart"
  instead of a black screen with an "Idle" phase.
- The compatibility ladder applies ASLR off, ARMv6 sysctls, `cortex-a7`,
  `max`, then an alternate ARM32 kernel if the crash repeats.

The remaining gate is a real boot of `Novara_OS_p500.zip` with a serial log
that contains `AEMU: alive ... servicemanager=up` and no SIGSEGV status. The
new CI job `armv7-rom-boot-gate` runs exactly that assertion when the
`NOVARA_ROM_URL` repository variable is set.

## Next step

Rebuild the ARM32 kernel and `aemu-init`, then boot `Novara_OS_p500.zip` with
`scripts/armv7-rom-boot-gate.sh`. If a service still SIGSEGVs, read the
`Fatal signal` fault address: `0xffff0fxx` means the kuser helper page,
`0x00000000` means a null property area, and a `pc` inside `/system/bin/linker`
means the linker could not map a DT_NEEDED library. Do not fall back to the
vendor SoC kernel; that path is explicitly excluded.
