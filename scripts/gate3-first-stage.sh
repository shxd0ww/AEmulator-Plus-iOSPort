#!/usr/bin/env bash
# Gate 3 fixture: build a synthetic system disk and prove the first-stage init
# mounts it read-only, creates an overlay, and execs the second-stage init.
# This is a mechanism test, not an Android boot claim.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${GATE3_WORK:-$ROOT/build/gate3}"
KERNEL="${GATE3_KERNEL:-$ROOT/build/gate1/out/Image}"
GATE1_INITRD="${GATE3_INITRD:-$ROOT/build/gate1/out/initramfs.cpio.gz}"
OUT="$WORK/out"
rm -rf "$OUT"
mkdir -p "$OUT/root" "$OUT/system/bin"

cat > "$OUT/system/build.prop" <<'PROP'
ro.build.fingerprint=aemu/first-stage/fixture:14/UP1A/eng:user/release-keys
ro.product.brand=aemu-fixture
ro.build.version.release=14
PROP
cat > "$OUT/system/bin/init" <<'INIT'
#!/bin/sh
echo "AEMU_GATE3_SECOND_STAGE"
echo "AEMU_GATE3_FINGERPRINT:$(grep ro.build.fingerprint /system/build.prop | cut -d= -f2)"
echo "AEMU_GATE3_BRAND:$(grep ro.product.brand /system/build.prop | cut -d= -f2)"
exec /bin/sh
INIT
chmod +x "$OUT/system/bin/init"

SYSTEM_IMG="$OUT/system.img"
truncate -s 32M "$SYSTEM_IMG"
mkfs.ext4 -F -q -L system -d "$OUT/system" "$SYSTEM_IMG"

(cd "$OUT/root" && gzip -dc "$GATE1_INITRD" | cpio -id --quiet)
cat > "$OUT/root/init" <<'INIT'
#!/bin/sh
export PATH=/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mkdir -p /system /upper /work /mnt/overlay /data
echo "AEMU_GATE3_FIRST_STAGE"
mount -t ext4 -o ro /dev/vda /system || { echo "AEMU_GATE3_SYSTEM_MOUNT_FAIL"; exec /bin/sh; }
echo "AEMU_GATE3_SYSTEM_MOUNT_OK"
mount -t tmpfs tmpfs /upper
mkdir -p /upper/upper /upper/work
mount -t overlay overlay -o lowerdir=/system,upperdir=/upper/upper,workdir=/upper/work /mnt/overlay || { echo "AEMU_GATE3_OVERLAY_FAIL"; exec /bin/sh; }
echo "AEMU_GATE3_OVERLAY_OK"
exec /mnt/overlay/system/bin/init
INIT
chmod +x "$OUT/root/init"
(cd "$OUT/root" && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -9 > "$OUT/initramfs-gate3.cpio.gz")

rm -f "$OUT/serial.log"
timeout 120 qemu-system-aarch64 \
    -machine virt,gic-version=3 -accel tcg,thread=multi -cpu max -smp 2 -m 2048 \
    -nodefaults -display none -monitor none -no-reboot \
    -serial "file:$OUT/serial.log" \
    -drive "file=$SYSTEM_IMG,if=virtio,format=raw,readonly=on" \
    -kernel "$KERNEL" -initrd "$OUT/initramfs-gate3.cpio.gz" \
    -append "console=ttyAMA0 rdinit=/init panic=-1" || true

test -s "$OUT/serial.log" || { echo "no serial log" >&2; exit 1; }
for marker in AEMU_GATE3_FIRST_STAGE AEMU_GATE3_SYSTEM_MOUNT_OK AEMU_GATE3_OVERLAY_OK AEMU_GATE3_SECOND_STAGE; do
    grep -q "$marker" "$OUT/serial.log" || { echo "missing $marker" >&2; tail -100 "$OUT/serial.log"; exit 1; }
done
echo "Gate 3 first-stage fixture passed:"
grep -E 'AEMU_GATE3_' "$OUT/serial.log"
(cd "$OUT" && sha256sum system.img initramfs-gate3.cpio.gz > SHA256SUMS)
