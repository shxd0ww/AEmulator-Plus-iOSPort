# QEMU probe

This is a device-only proof that QEMU system emulation runs on iOS. It is not
the main app and it does not boot Android yet.

## What it does

- `scripts/fetch-utm-qemu.sh` extracts the JIT-less QEMU system frameworks from
  the UTM SE IPA (GPL-3.0) and downloads an Alpine Linux kernel + initramfs.
- `QemuRunner` `dlopen`s `qemu-x86_64-softmmu.framework`, resolves
  `qemu_init`, `qemu_main_loop`, and `qemu_cleanup`, and runs QEMU on a
  background thread.
- QEMU exposes `-vnc 127.0.0.1:0`. `VNCClient` speaks RFB 3.8: Raw
  framebuffer updates in, absolute pointer events out. The screen shows those
  real pixels; dragging sends touch to the guest.
- QEMU writes its serial console to `Documents/serial.log`; the app tails that
  file. QEMU's stderr goes to `Documents/qemu-stderr.log`.
- There is no simulated boot state or placeholder frame.

The argv is the same one the CI smoke tests run on macOS:

```
qemu-system-x86_64 -machine pc -accel tcg,thread=single,tb-size=128
  -m 512 -nodefaults -vga std -vnc 127.0.0.1:0
  -serial file:serial.log -monitor none -no-reboot
  -L <bundle>/qemu -kernel vmlinuz -initrd initramfs
  -append "console=tty0 console=ttyS0 panic=-1"
```

## Build

```sh
./scripts/fetch-utm-qemu.sh
cd ios/QemuProbe
xcodegen generate
xcodebuild archive -project QemuProbe.xcodeproj -scheme QemuProbe \
  -configuration Release -sdk iphoneos \
  -archivePath build/QemuProbe.xcarchive \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

Then package `Payload/QemuProbe.app` as an unsigned IPA and sign it with your
usual sideload tool. The embedded frameworks are re-signed with the app.

## Why device only

The UTM SE frameworks are arm64 iOS dylibs. They cannot load in the iOS
simulator. The probe target is therefore built for `iphoneos` only.

## Next step

Boot an Android-x86 ISO with a real display. That needs the SPICE display/input
path (UTM's QEMU already ships `spice-server`) or a QEMU display backend that
renders into a Metal layer. Serial-only boot is the first milestone, not the
product.
