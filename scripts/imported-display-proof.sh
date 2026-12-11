#!/usr/bin/env bash
# Imported-ROM proof: build a CWM/TWRP-style ZIP, convert its system/ tree to
# ext4, then boot it with our generic ARM32 virt kernel. The vendor kernel in
# boot.img is deliberately never executed. The vendor init in this fixture
# writes a test pattern to /dev/fb0, so the final VNC frame proves the guest
# graphics path, not just a Linux console.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_ROOT="${WORK_ROOT:-${RUNNER_TEMP:-/tmp}/aemu-display}"
WORK="$WORK_ROOT/imported-arm32"
KERNEL="$ROOT/ios/QemuProbe/Resources/vmlinuz-arm32"
AEMU_INIT="$ROOT/ios/QemuProbe/Resources/aemu-init"
CROSS="${CROSS_COMPILE:-arm-linux-gnueabihf-}"
mkdir -p "$WORK" "$WORK/assets"

if [ ! -s "$KERNEL" ] || [ ! -s "$AEMU_INIT" ]; then
    echo "Building the generic ARM32 kernel and Alpine probe…"
    "$ROOT/scripts/build-arm32-virt-kernel.sh"
fi
cp "$AEMU_INIT" "$WORK/assets/aemu-init"
for name in init.rc ueventd.rc default.prop init.goldfish.rc; do
    cp "$ROOT/ios/AEmulatorApp/Resources/boot/$name" "$WORK/assets/$name"
done

"$CROSS"gcc -Os -static -s -o "$WORK/vendor_init" "$ROOT/native/arm32_init/fb_test.c"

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

ramdisk = cpio([("init", 0o100755, vendor_init)])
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

python3 - "$WORK" "$SYSTEM_IMAGE" "$INITRAMFS" <<'PY'
import hashlib
import json
import pathlib
import sys
import zipfile

work = pathlib.Path(sys.argv[1])
def digest(path):
    return hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()
with zipfile.ZipFile(work / "recovery.zip") as archive:
    boot_hash = hashlib.sha256(archive.read("boot.img")).hexdigest()
manifest = {
    "source_zip_sha256": digest(work / "recovery.zip"),
    "imported_boot_img_sha256": boot_hash,
    "system_image": sys.argv[2],
    "system_image_sha256": digest(sys.argv[2]),
    "generic_initramfs": sys.argv[3],
    "generic_initramfs_sha256": digest(sys.argv[3]),
    "vendor_kernel_booted": False,
}
(work / "provenance.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(json.dumps(manifest, indent=2))
PY

if [ "${AEMU_PREPARE_ONLY:-0}" = "1" ]; then
    echo "prepare_only=1"
    echo "system_image=$SYSTEM_IMAGE"
    echo "initramfs=$INITRAMFS"
    exit 0
fi

python3 "$ROOT/scripts/display_probe.py" \
    --guest imported-arm32-generic-kernel \
    --work "$WORK/probe" \
    --qmp-port "${QMP_PORT:-4680}" \
    --times 1,2,3,5,15,30 \
    --serial \
    --expect valid \
    -- qemu-system-aarch64 \
    -machine virt,highmem=off -cpu cortex-a15 -accel tcg,thread=multi -smp 2 -m 512 \
    -nodefaults -display none -vnc 127.0.0.1:7 \
    -device virtio-gpu-pci,id=video0 \
    -device qemu-xhci -device usb-tablet \
    -drive "file=$SYSTEM_IMAGE,if=none,id=system,format=raw" \
    -device virtio-blk-pci,drive=system \
    -monitor none -no-reboot \
    -kernel "$KERNEL" \
    -initrd "$INITRAMFS" \
    -append "console=ttyAMA0 earlycon=pl011,0x9000000 root=/dev/vda rw init=/init androidboot.hardware=ranchu"
