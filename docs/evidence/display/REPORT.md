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

## Next step

Trace the first vendor service SIGSEGV. The likely options are a missing
Android compatibility syscall/ioctl, a missing `/dev/log` logger node, or an
old bionic/static-linker assumption that the 5.10 kernel no longer satisfies.
Do not fall back to the vendor SoC kernel; that path is explicitly excluded.
