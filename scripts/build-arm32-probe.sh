#!/usr/bin/env bash
# Build the tiny ARMv7 init and Alpine userland probe. The probe runs on the
# same QEMU virt machine and virtio-gpu device as imported ROMs, so a visible
# pattern proves the whole graphics path before a ROM is attempted.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESOURCES="$ROOT/ios/QemuProbe/Resources"
CROSS="${CROSS_COMPILE:-arm-linux-gnueabihf-}"
ALPINE_VERSION="${ALPINE_VERSION:-3.20.3}"
WORK="${WORK:-$ROOT/build/arm32-probe}"
MINIROOT="$WORK/alpine-minirootfs-armv7.tar.gz"
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/armv7/alpine-minirootfs-${ALPINE_VERSION}-armv7.tar.gz"

mkdir -p "$RESOURCES" "$WORK"
"$CROSS"gcc -Os -static -s -o "$RESOURCES/aemu-init" "$ROOT/native/arm32_init/aemu_init.c"
"$CROSS"gcc -Os -static -s -o "$WORK/fb_test" "$ROOT/native/arm32_init/fb_test.c"

if [ ! -f "$MINIROOT" ]; then
    curl -L --fail --retry 3 --max-time 300 -o "$MINIROOT" "$ALPINE_URL"
fi

rm -rf "$WORK/rootfs"
mkdir -p "$WORK/rootfs/bin" "$WORK/rootfs/dev" "$WORK/rootfs/proc" \
         "$WORK/rootfs/sys" "$WORK/rootfs/lib" "$WORK/rootfs/tmp" "$WORK/rootfs/dev/graphics"
tar -xzf "$MINIROOT" -C "$WORK/rootfs"
cp "$WORK/rootfs/bin/busybox" "$WORK/rootfs/bin/busybox.alpine"
ln -sfn ld-musl-armhf.so.1 "$WORK/rootfs/lib/libc.musl-armv7.so.1"
for applet in sh mount ln echo sleep mkdir ls; do
    ln -sfn busybox.alpine "$WORK/rootfs/bin/$applet"
done
cp "$WORK/fb_test" "$WORK/rootfs/fb_test"
cat > "$WORK/rootfs/init" <<'EOF'
#!/bin/sh
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mount -t proc proc /proc
mount -t sysfs sys /sys
mkdir -p /dev/graphics
ln -sf /dev/fb0 /dev/graphics/fb0
echo "alpine-probe: stage=userspace"
ls -l /dev/fb0 /dev/dri 2>&1
/fb_test
EOF
chmod 755 "$WORK/rootfs/init" "$WORK/rootfs/fb_test"
(cd "$WORK/rootfs" && find . -print0 | cpio --null -o -H newc 2>/dev/null) \
    | gzip -9 > "$RESOURCES/initramfs-alpine-arm32"
echo "probe: $RESOURCES/initramfs-alpine-arm32 ($(stat -c%s "$RESOURCES/initramfs-alpine-arm32") bytes)"
