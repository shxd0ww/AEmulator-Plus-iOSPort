#!/usr/bin/env bash
# Boot a caller-supplied ARMv7 CWM/TWRP ROM and fail if init is stuck in the
# native-service SIGSEGV loop. This is the regression gate for the Novara_OS
# class of ROMs; set AEMU_ROM_ZIP (or NOVARA_ROM_URL in CI) to the ZIP.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROM="${AEMU_ROM_ZIP:-}"
if [ -z "$ROM" ] || [ ! -s "$ROM" ]; then
    echo "AEMU_ROM_ZIP is not set; skipping the real-ROM liveness gate."
    exit 0
fi

WORK="${WORK_ROOT:-${RUNNER_TEMP:-/tmp}/aemu-armv7-rom-gate}"
KERNEL="$ROOT/ios/QemuProbe/Resources/vmlinuz-arm32"
AEMU_INIT="$ROOT/ios/QemuProbe/Resources/aemu-init"
ASSETS="$WORK/assets"
SERIAL="$WORK/serial.log"
mkdir -p "$WORK" "$ASSETS"
for name in init.rc ueventd.rc default.prop init.goldfish.rc; do
    cp "$ROOT/ios/AEmulatorApp/Resources/boot/$name" "$ASSETS/$name"
done
cp "$AEMU_INIT" "$ASSETS/aemu-init"
test -s "$KERNEL"

swift build --package-path "$ROOT/ios/AEmulatorCore" --product GenericBootTool >/dev/null
"$ROOT/ios/AEmulatorCore/.build/debug/GenericBootTool" "$ROM" "$WORK/rom" "$KERNEL" "$ASSETS" > "$WORK/prepared.json"
eval "$(python3 - "$WORK/prepared.json" <<'PY'
import json, shlex, sys
p = json.load(open(sys.argv[1]))
print("SYSTEM_IMAGE=" + shlex.quote(p["system_image"]))
print("INITRAMFS=" + shlex.quote(p["initrd"]))
print("DATA_IMAGE=" + shlex.quote(p["data_image"]))
print("CMDLINE=" + shlex.quote(p["cmdline"]))
PY
)"
test -s "$SYSTEM_IMAGE"
test -s "$INITRAMFS"
test -s "$DATA_IMAGE"

set +e
timeout "${AEMU_GATE_TIMEOUT:-240}" qemu-system-aarch64 \
    -machine virt,highmem=off -cpu cortex-a15 \
    -accel tcg,thread=multi,tb-size=128 -smp 2 -m 1024 \
    -rtc clock=host -nodefaults -vga none -display none \
    -monitor none -no-reboot -serial "file:$SERIAL" \
    -device virtio-gpu-pci,id=video0 -device qemu-xhci -device usb-tablet \
    -drive "file=$SYSTEM_IMAGE,if=none,id=system,format=raw,readonly=on" \
    -device virtio-blk-pci,drive=system \
    -drive "file=$DATA_IMAGE,if=none,id=data,format=raw" \
    -device virtio-blk-pci,drive=data \
    -kernel "$KERNEL" -initrd "$INITRAMFS" -append "$CMDLINE" >/dev/null 2>&1
set -e

echo "--- last serial lines ---"
tail -80 "$SERIAL" || true
if grep -qE 'property-area create failed:.*(Is a directory|File exists)' "$SERIAL"; then
    echo "FAIL: /dev/__properties__ has the wrong type for this Android SDK" >&2
    exit 1
fi
if grep -qE 'waitpid returned pid [0-9]+, status = 0000000b' "$SERIAL"; then
    echo "FAIL: init is reaping native services with SIGSEGV" >&2
    exit 1
fi
if ! grep -qE 'AEMU: alive .*servicemanager=up' "$SERIAL"; then
    echo "FAIL: servicemanager never became alive" >&2
    exit 1
fi
echo "PASS: servicemanager is alive and no native-service SIGSEGV loop was observed"
