#!/usr/bin/env bash
# Gate 2: build ext4, erofs, f2fs and sparse->raw fixtures, attach them as
# read-only virtio-blk disks and prove the Gate 1 kernel mounts all of them.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${GATE2_WORK:-$ROOT/build/gate2}"
KERNEL="${GATE2_KERNEL:-$ROOT/build/gate1/out/Image}"
GATE1_INITRD="${GATE2_INITRD:-$ROOT/build/gate1/out/initramfs.cpio.gz}"
OUT="$WORK/out"
rm -rf "$OUT"
mkdir -p "$OUT/images" "$OUT/root"

command -v qemu-system-aarch64 >/dev/null || { echo "missing qemu-system-aarch64" >&2; exit 2; }
test -s "$KERNEL" || { echo "missing Gate 1 kernel: $KERNEL" >&2; exit 2; }
test -s "$GATE1_INITRD" || { echo "missing Gate 1 initramfs: $GATE1_INITRD" >&2; exit 2; }

echo "== building filesystem fixtures =="
EXT4="$OUT/images/system.ext4"
truncate -s 16M "$EXT4"
mkfs.ext4 -F -q -L system "$EXT4"

mkdir -p "$OUT/images/erofs-root"
printf 'gate2 erofs\n' > "$OUT/images/erofs-root/README"
mkfs.erofs -q "$OUT/images/system.erofs" "$OUT/images/erofs-root"

F2FS="$OUT/images/userdata.f2fs"
truncate -s 32M "$F2FS"
mkfs.f2fs -q -f "$F2FS" >/dev/null

python3 - "$EXT4" "$OUT/images/system.sparse.img" <<'PY'
import struct, sys
raw = open(sys.argv[1], 'rb').read()
block = 4096
chunks = (len(raw) + block - 1) // block
with open(sys.argv[2], 'wb') as out:
    out.write(struct.pack('<IHHHHIIII', 0xED26FF3A, 1, 0, 28, 12, block, chunks, chunks, 0))
    for i in range(chunks):
        data = raw[i * block:(i + 1) * block].ljust(block, b'\0')
        out.write(struct.pack('<HHII', 0xCAC1, 0, 1, 12 + block))
        out.write(data)
PY
python3 scripts/sparse-expand.py "$OUT/images/system.sparse.img" "$OUT/images/system.sparse.raw"

echo "== rebuilding initramfs with mount probe =="
(cd "$OUT/root" && gzip -dc "$GATE1_INITRD" | cpio -id --quiet)
cat > "$OUT/root/init" <<'INIT'
#!/bin/sh
export PATH=/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
echo "AEMU_GATE2_BOOT_OK"
for spec in "vda ext4 ext4" "vdb erofs erofs" "vdc f2fs f2fs" "vdd ext4 sparse-raw"; do
  set -- $spec
  dev="/dev/$1"; type="$2"; label="$3"
  mkdir -p "/mnt/$label"
  if mount -t "$type" -o ro "$dev" "/mnt/$label" 2>/tmp/mount.err; then
    echo "AEMU_GATE2_MOUNT_OK:$label"
    ls -la "/mnt/$label" | head -3
    umount "/mnt/$label"
  else
    echo "AEMU_GATE2_MOUNT_FAIL:$label:$(cat /tmp/mount.err)"
  fi
done
echo "AEMU_GATE2_DONE"
exec /bin/sh
INIT
chmod +x "$OUT/root/init"
(cd "$OUT/root" && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -9 > "$OUT/initramfs-gate2.cpio.gz")

echo "== booting mount probe =="
rm -f "$OUT/serial.log"
timeout 120 qemu-system-aarch64 \
    -machine virt,gic-version=3 -accel tcg,thread=multi -cpu max -smp 2 -m 2048 \
    -nodefaults -display none -monitor none -no-reboot \
    -serial "file:$OUT/serial.log" \
    -drive "file=$EXT4,if=virtio,format=raw,readonly=on" \
    -drive "file=$OUT/images/system.erofs,if=virtio,format=raw,readonly=on" \
    -drive "file=$F2FS,if=virtio,format=raw,readonly=on" \
    -drive "file=$OUT/images/system.sparse.raw,if=virtio,format=raw,readonly=on" \
    -kernel "$KERNEL" -initrd "$OUT/initramfs-gate2.cpio.gz" \
    -append "console=ttyAMA0 rdinit=/init panic=-1" || true

test -s "$OUT/serial.log" || { echo "no serial log" >&2; exit 1; }
grep -q "AEMU_GATE2_BOOT_OK" "$OUT/serial.log" || { tail -100 "$OUT/serial.log"; exit 1; }
for label in ext4 erofs f2fs sparse-raw; do
  grep -q "AEMU_GATE2_MOUNT_OK:$label" "$OUT/serial.log" || { echo "mount failed: $label" >&2; tail -100 "$OUT/serial.log"; exit 1; }
done
echo "Gate 2 image mount passed:"
grep -E 'AEMU_GATE2_(BOOT_OK|MOUNT_OK|DONE)' "$OUT/serial.log"
(cd "$OUT" && sha256sum images/system.ext4 images/system.erofs images/userdata.f2fs images/system.sparse.img images/system.sparse.raw > SHA256SUMS)
