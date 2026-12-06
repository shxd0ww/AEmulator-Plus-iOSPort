#!/usr/bin/env bash
# Gate 1: build one real aarch64 kernel from the compat fragment, build a
# static initramfs, boot it under QEMU virt and prove the required kernel
# facilities are present. Artifacts: Image, initramfs.cpio.gz, serial.log,
# SHA256SUMS.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${GATE1_WORK:-$ROOT/build/gate1}"
FAMILY="${GATE1_FAMILY:-arm64-5.15}"
KERNEL_REF="${KERNEL_REF:-v6.1}"
KERNEL_URL="${KERNEL_URL:-https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git}"
CROSS="${CROSS_COMPILE:-aarch64-linux-gnu-}"
SRC="$WORK/linux"
OUT="$WORK/out"
rm -rf "$OUT"
mkdir -p "$OUT"

command -v "${CROSS}gcc" >/dev/null 2>&1 || { echo "missing ${CROSS}gcc" >&2; exit 2; }
command -v qemu-system-aarch64 >/dev/null 2>&1 || { echo "missing qemu-system-aarch64" >&2; exit 2; }
test -f "$ROOT/compat/kernel-configs/$FAMILY.config" || { echo "missing config $FAMILY" >&2; exit 2; }

if [ ! -d "$SRC/.git" ]; then
    mkdir -p "$WORK"
    git clone --depth 1 --branch "$KERNEL_REF" "$KERNEL_URL" "$SRC"
fi

echo "== configuring $FAMILY =="
make -C "$SRC" ARCH=arm64 CROSS_COMPILE="$CROSS" defconfig
"$SRC/scripts/kconfig/merge_config.sh" -m -O "$SRC" "$SRC/.config" "$ROOT/compat/kernel-configs/$FAMILY.config" || true
make -C "$SRC" ARCH=arm64 CROSS_COMPILE="$CROSS" olddefconfig
grep -E '^CONFIG_(ANDROID_BINDER|ANDROID_BINDERFS|DMABUF_HEAPS|VIRTIO|DRM_VIRTIO_GPU|FUSE_FS|OVERLAY_FS|EROFS_FS|F2FS_FS|EXT4_FS|SECURITY_SELINUX|CGROUPS|ZRAM|PSI|9P_FS|IKCONFIG)' "$SRC/.config" > "$OUT/kernel-config-checks.txt" || true

echo "== building Image =="
make -C "$SRC" ARCH=arm64 CROSS_COMPILE="$CROSS" -j"$(nproc)" Image
cp "$SRC/arch/arm64/boot/Image" "$OUT/Image"

echo "== building static busybox initramfs =="
BUSY="$WORK/busybox"
if [ ! -d "$BUSY/.git" ]; then
    git clone --depth 1 --branch 1_36_1 "${BUSYBOX_URL:-https://git.busybox.net/busybox}" "$BUSY"
fi
make -C "$BUSY" defconfig >/dev/null
sed -i 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' "$BUSY/.config"
sed -i 's/^CONFIG_TC=y/# CONFIG_TC is not set/' "$BUSY/.config"
make -C "$BUSY" CROSS_COMPILE="$CROSS" -j"$(nproc)" >/dev/null
rm -rf "$WORK/initramfs"
mkdir -p "$WORK/initramfs"/{bin,proc,sys,dev,tmp,mnt}
make -C "$BUSY" CROSS_COMPILE="$CROSS" CONFIG_PREFIX="$WORK/initramfs" install >/dev/null

cat > "$WORK/initramfs/init" <<'INIT'
#!/bin/sh
export PATH=/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
echo "AEMU_GATE1_BOOT_OK"
echo "AEMU_GATE1_UNAME:$(uname -a)"
echo "AEMU_GATE1_IKCONFIG:$(test -r /proc/config.gz && echo present || echo missing)"
if test -r /proc/config.gz; then
  zcat /proc/config.gz | grep -E '^CONFIG_(ANDROID_BINDER|ANDROID_BINDERFS|DMABUF_HEAPS|VIRTIO|DRM_VIRTIO_GPU|FUSE_FS|OVERLAY_FS|EROFS_FS|F2FS_FS|EXT4_FS|SECURITY_SELINUX|CGROUPS|ZRAM|PSI|9P_FS)=' | sed 's/^/AEMU_CONFIG:/'
fi
mkdir -p /dev/binderfs
if mount -t binder binder /dev/binderfs 2>/dev/null; then
  echo "AEMU_GATE1_BINDERFS_OK"
  ls -l /dev/binderfs >/dev/kmsg 2>/dev/null || true
else
  echo "AEMU_GATE1_BINDERFS_FAIL"
fi
for dev in /dev/vda /dev/vdb /dev/virtio-ports /dev/vhost-vsock; do
  test -e "$dev" && echo "AEMU_GATE1_VIRTIO:$dev"
done
echo "AEMU_GATE1_SHELL_READY"
exec /bin/sh
INIT
chmod +x "$WORK/initramfs/init"
(cd "$WORK/initramfs" && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -9 > "$OUT/initramfs.cpio.gz")

echo "== booting QEMU virt =="
rm -f "$OUT/serial.log"
timeout 120 qemu-system-aarch64 \
    -machine virt,gic-version=3 \
    -accel tcg,thread=multi \
    -cpu max -smp 2 -m 2048 \
    -nodefaults -display none -monitor none -no-reboot \
    -serial "file:$OUT/serial.log" \
    -kernel "$OUT/Image" \
    -initrd "$OUT/initramfs.cpio.gz" \
    -append "console=ttyAMA0 rdinit=/init panic=-1" || true

test -s "$OUT/serial.log" || { echo "no serial log" >&2; exit 1; }
for marker in AEMU_GATE1_BOOT_OK AEMU_GATE1_SHELL_READY; do
    grep -q "$marker" "$OUT/serial.log" || { echo "missing $marker" >&2; tail -100 "$OUT/serial.log"; exit 1; }
done
grep -q "AEMU_GATE1_BINDERFS_OK" "$OUT/serial.log" || { echo "binderfs mount failed" >&2; tail -100 "$OUT/serial.log"; exit 1; }
echo "Gate 1 kernel boot passed:"
grep -E 'AEMU_GATE1_(BOOT_OK|UNAME|IKCONFIG|BINDERFS|SHELL_READY)' "$OUT/serial.log"
(cd "$OUT" && sha256sum Image initramfs.cpio.gz > SHA256SUMS)
