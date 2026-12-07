#!/usr/bin/env bash
# Build self-contained Alpine control initramfs images that draw a real
# userspace framebuffer pattern. The netboot initramfs used previously has no
# root media and drops to an emergency shell, so it can never prove pixels.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESOURCES="$ROOT/ios/QemuProbe/Resources"
WORK="${WORK:-$ROOT/build/display-control}"
VERSION="${ALPINE_VERSION:-3.20.3}"
mkdir -p "$RESOURCES" "$WORK"

build_one() {
    arch="$1"
    cross="$2"
    url="https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/${arch}/alpine-minirootfs-${VERSION}-${arch}.tar.gz"
    mini="$WORK/alpine-minirootfs-${VERSION}-${arch}.tar.gz"
    root="$WORK/rootfs-${arch}"
    [ -s "$mini" ] || curl -L --fail --retry 3 --max-time 600 -o "$mini" "$url"
    "${cross}gcc" -Os -static -s -o "$WORK/fb_test-${arch}" "$ROOT/native/arm32_init/fb_test.c"
    rm -rf "$root"
    mkdir -p "$root"
    tar -xzf "$mini" -C "$root"
    cp "$WORK/fb_test-${arch}" "$root/fb_test"
    netboot="$WORK/initramfs-virt-${arch}"
    [ -s "$netboot" ] || curl -L --fail --retry 3 --max-time 600 -o "$netboot" \
        "https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/${arch}/netboot/initramfs-virt"
    moddir="$WORK/netboot-${arch}"
    rm -rf "$moddir"; mkdir -p "$moddir"
    (cd "$moddir" && zcat "$netboot" | cpio -idm --quiet 2>/dev/null)
    cp -a "$moddir/lib/modules" "$root/lib/"
    cat > "$root/init" <<'INIT'
#!/bin/sh
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
modprobe virtio_gpu 2>/dev/null || true
modprobe virtio_pci 2>/dev/null || true
modprobe simpledrm 2>/dev/null || true
for i in $(seq 1 100); do
    [ -e /dev/fb0 ] && break
    sleep 0.1
done
echo "display-control: fb0=$([ -e /dev/fb0 ] && echo yes || echo no)"
[ -e /dev/fb0 ] || { echo "display-control: no /dev/fb0" >&2; sleep 3600; }
/fb_test
INIT
    chmod 755 "$root/init" "$root/fb_test"
    (cd "$root" && find . -print0 | cpio --null -o -H newc 2>/dev/null) \
        | gzip -9 > "$RESOURCES/initramfs-control-${arch}"
    echo "display-control: $RESOURCES/initramfs-control-${arch} ($(stat -c%s "$RESOURCES/initramfs-control-${arch}") bytes)"
}

build_one aarch64 aarch64-linux-gnu-
build_one x86_64 ""
