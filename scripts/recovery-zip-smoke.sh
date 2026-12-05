#!/usr/bin/env bash
# Boots a synthetic CWM/TWRP-style ZIP through RecoveryZip.prepare and QEMU.
# The ZIP holds an Android boot image (Alpine kernel + initramfs) and a
# system/ tree; the Swift tool must extract it and inject the tree.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/recovery-smoke"
KERNEL_BASE="${KERNEL_BASE:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/netboot}"
rm -rf "$WORK"
mkdir -p "$WORK"

echo "Downloading the synthetic boot kernel and initramfs…"
curl -L --fail --retry 3 --max-time 300 -o "$WORK/vmlinuz" "$KERNEL_BASE/vmlinuz-virt"
curl -L --fail --retry 3 --max-time 300 -o "$WORK/initramfs" "$KERNEL_BASE/initramfs-virt"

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
cmdline = b"console=tty0 console=ttyS0 panic=-1"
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
test "$ARCH" = "x86"
test "$SYSTEM" -ge 2
test -s "$KERNEL"
test -s "$RAMDISK"

echo "Booting the extracted kernel and ramdisk…"
qemu-system-x86_64 \
    -machine pc \
    -accel tcg,thread=single,tb-size=64 \
    -smp 2 -m 512 \
    -nodefaults -vga std \
    -vnc 127.0.0.1:7 \
    -serial "file:$WORK/serial.log" \
    -monitor none -no-reboot \
    -kernel "$KERNEL" \
    -initrd "$RAMDISK" \
    -append "console=tty0 console=ttyS0 panic=-1" \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!
trap 'kill "$QPID" 2>/dev/null || true' EXIT

for _ in $(seq 1 30); do
    if grep -q "Linux version" "$WORK/serial.log" 2>/dev/null; then break; fi
    sleep 1
done
sleep 8
grep -q "Linux version" "$WORK/serial.log"
vncdotool -s 127.0.0.1::5907 capture "$WORK/screen.png"

python3 - "$WORK/screen.png" <<'PY'
import sys
from PIL import Image
image = Image.open(sys.argv[1]).convert("RGB")
colors = image.getcolors(maxcolors=1_000_000) or []
nonblack = sum(count for count, (r, g, b) in colors if r + g + b > 30)
print("nonblack pixels", nonblack)
assert nonblack > 100
PY

echo "Recovery ZIP smoke passed."
