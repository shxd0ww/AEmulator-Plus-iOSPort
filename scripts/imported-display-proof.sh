#!/usr/bin/env bash
# Imports a CWM/TWRP-style ZIP through the same RecoveryZip path the app uses,
# records the hashes of the imported boot image and extracted kernel/ramdisk,
# then boots exactly those extracted files and captures real pixels.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_ROOT="${WORK_ROOT:-${RUNNER_TEMP:-/tmp}/aemu-display}"
CACHE="${AEMU_CACHE:-$WORK_ROOT/cache}"
WORK="$WORK_ROOT/imported"
KERNEL_BASE="${KERNEL_BASE:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/netboot}"
mkdir -p "$WORK" "$CACHE"

if [ ! -s "$CACHE/vmlinuz-x86_64" ]; then
    curl -L --fail --retry 3 --max-time 300 -o "$CACHE/vmlinuz-x86_64" "$KERNEL_BASE/vmlinuz-virt"
fi
if [ ! -s "$CACHE/initramfs-x86_64" ]; then
    curl -L --fail --retry 3 --max-time 300 -o "$CACHE/initramfs-x86_64" "$KERNEL_BASE/initramfs-virt"
fi

python3 - "$WORK" "$CACHE" <<'PY'
import pathlib
import struct
import sys
import zipfile

work = pathlib.Path(sys.argv[1])
cache = pathlib.Path(sys.argv[2])
kernel = (cache / "vmlinuz-x86_64").read_bytes()
ramdisk = (cache / "initramfs-x86_64").read_bytes()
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
PY

"${SWIFT_BIN:-$(command -v swift || echo /usr/libexec/swift/bin/swift)}" build --package-path "$ROOT/ios/AEmulatorCore" --product RecoveryZipTool
TOOL="$ROOT/ios/AEmulatorCore/.build/debug/RecoveryZipTool"
"$TOOL" "$WORK/recovery.zip" "$WORK/extracted" | tee "$WORK/tool.txt"

ARCH="$(sed -n 's/^arch=//p' "$WORK/tool.txt")"
KERNEL="$(sed -n 's/^kernel=//p' "$WORK/tool.txt")"
RAMDISK="$(sed -n 's/^ramdisk=//p' "$WORK/tool.txt")"
CMDLINE="$(sed -n 's/^cmdline=//p' "$WORK/tool.txt")"
SYSTEM="$(sed -n 's/^system=//p' "$WORK/tool.txt")"
test "$ARCH" = "x86"
test "$SYSTEM" -ge 2
test -s "$KERNEL"
test -s "$RAMDISK"

python3 - "$WORK" "$KERNEL" "$RAMDISK" <<'PY'
import hashlib
import json
import pathlib
import sys

work = pathlib.Path(sys.argv[1])
def digest(path):
    return hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()
imported_zip = work / "recovery.zip"
with __import__("zipfile").ZipFile(imported_zip) as archive:
    boot_hash = hashlib.sha256(archive.read("boot.img")).hexdigest()
manifest = {
    "source_zip": str(imported_zip),
    "source_zip_sha256": digest(imported_zip),
    "imported_boot_img_sha256": boot_hash,
    "extracted_kernel": sys.argv[2],
    "extracted_kernel_sha256": digest(sys.argv[2]),
    "extracted_ramdisk": sys.argv[3],
    "extracted_ramdisk_sha256": digest(sys.argv[3]),
}
(work / "provenance.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(json.dumps(manifest, indent=2))
PY

python3 "$ROOT/scripts/display_probe.py" \
    --guest imported-cwm-twrp-zip \
    --work "$WORK/probe" \
    --qmp-port "${QMP_PORT:-4680}" \
    --times 1,2,3,5,15,30 \
    --serial \
    --expect valid \
    -- qemu-system-x86_64 \
    -machine pc \
    -accel tcg,thread=multi \
    -smp 2 -m 512 \
    -nodefaults \
    -display none \
    -vnc 127.0.0.1:7 \
    -device VGA,id=video0 \
    -monitor none -no-reboot \
    -kernel "$KERNEL" \
    -initrd "$RAMDISK" \
    -append "$CMDLINE"
