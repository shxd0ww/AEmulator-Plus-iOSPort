#!/usr/bin/env bash
# Exercise the imported-ROM path without booting the ROM's vendor kernel.
# A synthetic boot.img supplies a vendor init binary; the guest is started
# with our generic ARM32 virt kernel, a generated initramfs and an ext4
# system.img built from the ZIP's system/ tree.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/armv7-recovery-smoke"
KERNEL="${ARM32_KERNEL:-$ROOT/ios/QemuProbe/Resources/vmlinuz-arm32}"
AEMU_INIT="${AEMU_INIT:-$ROOT/ios/QemuProbe/Resources/aemu-init}"
CROSS="${CROSS_COMPILE:-arm-linux-gnueabihf-}"
rm -rf "$WORK"
mkdir -p "$WORK/assets" "$WORK/extracted"

if [ ! -s "$KERNEL" ] || [ ! -s "$AEMU_INIT" ]; then
    echo "Generic ARM32 kernel/init is missing; run scripts/build-arm32-virt-kernel.sh first." >&2
    exit 1
fi
cp "$AEMU_INIT" "$WORK/assets/aemu-init"
cp "$ROOT/ios/AEmulatorApp/Resources/boot/init.rc" "$WORK/assets/init.rc"
cp "$ROOT/ios/AEmulatorApp/Resources/boot/ueventd.rc" "$WORK/assets/ueventd.rc"
cp "$ROOT/ios/AEmulatorApp/Resources/boot/default.prop" "$WORK/assets/default.prop"
cp "$ROOT/ios/AEmulatorApp/Resources/boot/init.goldfish.rc" "$WORK/assets/init.goldfish.rc"

"$CROSS"gcc -Os -static -s -o "$WORK/vendor_init" "$ROOT/native/arm32_init/vendor_init.c"

python3 - "$WORK" <<'PY'
import pathlib
import struct
import sys
import zipfile

work = pathlib.Path(sys.argv[1])
vendor_init = (work / "vendor_init").read_bytes()
page = 2048

def cpio(entries):
    out = bytearray()
    inode = 1
    for name, mode, data in entries:
        nameb = name.encode() + b"\0"
        fields = [inode, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(nameb), 0]
        out += ("070701" + "".join(f"{x:08X}" for x in fields)).encode()
        out += nameb
        out += b"\0" * ((-len(out)) % 4)
        out += data
        out += b"\0" * ((-len(out)) % 4)
        inode += 1
    out += b"070701" + b"0" * 88 + b"0000000B" + b"0" * 8 + b"TRAILER!!!\0"
    out += b"\0" * ((-len(out)) % 4)
    return bytes(out)

ramdisk = cpio([("init", 0o100755, vendor_init), ("init.rc", 0o100644, b"on boot\n")])
header = bytearray(page)
header[0:8] = b"ANDROID!"
struct.pack_into("<I", header, 8, len(vendor_init))
struct.pack_into("<I", header, 16, len(ramdisk))
struct.pack_into("<I", header, 36, page)
struct.pack_into("<I", header, 40, 0)
cmdline = b"console=ttyMSM2,115200n8 androidboot.hardware=thunderg"
header[64:64 + len(cmdline)] = cmdline
image = bytes(header) + vendor_init + b"\0" * ((-len(vendor_init)) % page)
image += ramdisk + b"\0" * ((-len(ramdisk)) % page)

with zipfile.ZipFile(work / "recovery.zip", "w", zipfile.ZIP_STORED) as archive:
    archive.writestr("boot.img", image)
    archive.writestr("system/build.prop", "ro.build.version.sdk=19\n")
    archive.writestr("system/bin/hello", "#!/system/bin/sh\necho hello\n")
PY

swift build --package-path "$ROOT/ios/AEmulatorCore" --product RecoveryZipTool >/dev/null
AEMU_BOOT_ASSETS="$WORK/assets" \
    "$ROOT/ios/AEmulatorCore/.build/debug/RecoveryZipTool" "$WORK/recovery.zip" "$WORK/extracted" \
    | tee "$WORK/tool.txt"

ARCH=$(sed -n 's/^arch=//p' "$WORK/tool.txt")
SYSTEM=$(sed -n 's/^system=//p' "$WORK/tool.txt")
INITRAMFS=$(sed -n 's/^initramfs=//p' "$WORK/tool.txt")
SYSTEM_IMAGE=$(sed -n 's/^system-image=//p' "$WORK/tool.txt")
test "$ARCH" = "arm"
test "$SYSTEM" -ge 2
test -s "$INITRAMFS"
test -s "$SYSTEM_IMAGE"

qemu-system-aarch64 \
    -M virt,highmem=off -cpu cortex-a15 -smp 2 -m 512 \
    -nodefaults -display none \
    -device virtio-gpu-pci,id=video0 \
    -device qemu-xhci -device usb-tablet \
    -drive "file=$SYSTEM_IMAGE,if=none,id=system,format=raw" \
    -device virtio-blk-pci,drive=system \
    -vnc 127.0.0.1:8 \
    -chardev "file,id=serial0,path=$WORK/serial.log" -serial chardev:serial0 \
    -monitor none -no-reboot \
    -kernel "$KERNEL" -initrd "$INITRAMFS" \
    -append "console=ttyAMA0 earlycon=pl011,0x9000000 root=/dev/vda rw init=/init androidboot.hardware=ranchu" \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!
trap 'kill "$QPID" 2>/dev/null || true' EXIT

for _ in $(seq 1 40); do
    if grep -q "vendor-init: stage=userspace" "$WORK/serial.log" 2>/dev/null; then break; fi
    sleep 1
done
grep -q "aemu-init: stage=system-mounted" "$WORK/serial.log"
grep -q "aemu-init: stage=fb0-present" "$WORK/serial.log"
grep -q "vendor-init: stage=userspace" "$WORK/serial.log"
echo "ARMv7 imported-ROM path reached KERNEL_REACHED_USERSPACE + FB0_OR_DRM_SCANOUT + vendor init."
