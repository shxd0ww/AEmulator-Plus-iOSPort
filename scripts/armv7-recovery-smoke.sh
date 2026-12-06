#!/usr/bin/env bash
# Boots an ARMv7 CWM/TWRP-style ZIP through RecoveryZip.prepare.
# AArch64 QEMU carries the 32-bit CPU models, so `virt` + cortex-a15 is the
# same path the iOS app uses for an ARMv7 boot.img.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/armv7-recovery-smoke"
KERNEL_BASE="${KERNEL_BASE:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/armv7/netboot}"
rm -rf "$WORK"
mkdir -p "$WORK"

echo "Downloading the ARMv7 boot kernel and initramfs…"
curl -L --fail --retry 3 --max-time 300 -o "$WORK/vmlinuz" "$KERNEL_BASE/vmlinuz-lts"
curl -L --fail --retry 3 --max-time 300 -o "$WORK/initramfs" "$KERNEL_BASE/initramfs-lts"

python3 - "$WORK" <<'PY'
import pathlib
import struct
import sys
import zipfile

work = pathlib.Path(sys.argv[1])
kernel = (work / "vmlinuz").read_bytes()
ramdisk = (work / "initramfs").read_bytes()
page = 2048
header = bytearray(page)
header[0:8] = b"ANDROID!"
struct.pack_into("<I", header, 8, len(kernel))
struct.pack_into("<I", header, 16, len(ramdisk))
struct.pack_into("<I", header, 36, page)
struct.pack_into("<I", header, 40, 0)
cmdline = b"console=ttyAMA0 console=tty0 panic=-1"
header[64:64 + len(cmdline)] = cmdline
image = bytes(header) + kernel + b"\0" * ((-len(kernel)) % page)
image += ramdisk + b"\0" * ((-len(ramdisk)) % page)

with zipfile.ZipFile(work / "recovery.zip", "w", zipfile.ZIP_STORED) as archive:
    archive.writestr("boot.img", image)
    archive.writestr("system/build.prop", "ro.build.version.sdk=19\n")
    archive.writestr("system/bin/hello", "#!/system/bin/sh\necho hello\n")
print("zip bytes", (work / "recovery.zip").stat().st_size)
PY

echo "Building RecoveryZipTool…"
swift build --package-path "$ROOT/ios/AEmulatorCore" --product RecoveryZipTool
TOOL="$ROOT/ios/AEmulatorCore/.build/debug/RecoveryZipTool"
"$TOOL" "$WORK/recovery.zip" "$WORK/extracted" | tee "$WORK/tool.txt"

ARCH=$(sed -n 's/^arch=//p' "$WORK/tool.txt")
KERNEL=$(sed -n 's/^kernel=//p' "$WORK/tool.txt")
RAMDISK=$(sed -n 's/^ramdisk=//p' "$WORK/tool.txt")
SYSTEM=$(sed -n 's/^system=//p' "$WORK/tool.txt")
test "$ARCH" = "arm"
test "$SYSTEM" -ge 2
test -s "$KERNEL"
test -s "$RAMDISK"

echo "Booting the extracted ARMv7 kernel and ramdisk…"
qemu-system-aarch64 \
    -M virt \
    -cpu cortex-a15 \
    -smp 2 -m 512 \
    -nodefaults \
    -device virtio-gpu-pci \
    -vnc 127.0.0.1:8 \
    -serial "file:$WORK/serial.log" \
    -monitor none -no-reboot \
    -kernel "$KERNEL" \
    -initrd "$RAMDISK" \
    -append "console=ttyAMA0 console=tty0 panic=-1" \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!
trap 'kill "$QPID" 2>/dev/null || true' EXIT

for _ in $(seq 1 30); do
    if grep -q "Linux version" "$WORK/serial.log" 2>/dev/null; then break; fi
    sleep 1
done
grep -q "Linux version" "$WORK/serial.log"

# This job proves the ARMv7 boot.img extraction and kernel handoff. The
# Alpine ARMv7 initramfs does not load virtio-gpu, so QEMU correctly keeps
# showing its no-scanout placeholder. Pixel proof runs in display-proof for
# x86 and aarch64 guests; do not treat this placeholder as a display pass.
if grep -q "fbcon: Taking over console" "$WORK/serial.log"; then
    echo "ARMv7 guest reached its framebuffer console."
fi

echo "ARMv7 recovery ZIP smoke passed."
