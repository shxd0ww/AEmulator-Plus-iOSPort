#!/usr/bin/env bash
# CI benchmark for the fast-profile launch and qcow2 snapshot resume.
#
# Set AEMU_ROM_ZIP to a real CWM/TWRP ZIP (for example a CM7 fixture) to
# measure that ROM. Without it the script builds the repository's synthetic
# CWM fixture. The synthetic fixture proves the engine, QEMU profile,
# snapshot and frame path; it is NOT a claim that Android reached its
# launcher. Only a captured launcher frame plus sys.boot_completed=1 may be
# recorded as a home-screen result.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${WORK_ROOT:-${RUNNER_TEMP:-/tmp}/aemu-fastboot}"
KERNEL="$ROOT/ios/QemuProbe/Resources/vmlinuz-arm32"
AEMU_INIT="$ROOT/ios/QemuProbe/Resources/aemu-init"
ASSETS="$WORK/assets"
mkdir -p "$WORK" "$ASSETS" "$WORK/snapshots"

for name in init.rc ueventd.rc default.prop init.goldfish.rc; do
    cp "$ROOT/ios/AEmulatorApp/Resources/boot/$name" "$ASSETS/$name"
done
cp "$AEMU_INIT" "$ASSETS/aemu-init"
test -s "$KERNEL"
test -s "$AEMU_INIT"

SYSTEM_IMAGE=""
INITRAMFS=""
DATA_IMAGE=""
CMDLINE=""
FIXTURE="synthetic-cwm"
if [ -n "${AEMU_ROM_ZIP:-}" ]; then
    FIXTURE="$(basename "$AEMU_ROM_ZIP")"
    swift build --package-path "$ROOT/ios/AEmulatorCore" --product GenericBootTool >/dev/null
    "$ROOT/ios/AEmulatorCore/.build/debug/GenericBootTool" \
        "$AEMU_ROM_ZIP" "$WORK/rom" "$KERNEL" "$ASSETS" > "$WORK/prepared.json"
    eval "$(python3 - "$WORK/prepared.json" <<'PY'
import json, shlex, sys
p = json.load(open(sys.argv[1]))
print("SYSTEM_IMAGE=" + shlex.quote(p.get("system_image", "")))
print("INITRAMFS=" + shlex.quote(p["initrd"]))
print("DATA_IMAGE=" + shlex.quote(p["data_image"]))
print("CMDLINE=" + shlex.quote(p["cmdline"]))
PY
)"
else
    AEMU_PREPARE_ONLY=1 bash "$ROOT/scripts/imported-display-proof.sh" > "$WORK/fixture.txt"
    eval "$(sed -n 's/^system_image=/SYSTEM_IMAGE=/p; s/^initramfs=/INITRAMFS=/p' "$WORK/fixture.txt")"
    DATA_IMAGE="$WORK/data.img"
    rm -f "$DATA_IMAGE"
    CMDLINE="console=tty0 console=ttyAMA0 earlycon=pl011,0x9000000 ignore_loglevel loglevel=8 printk.devkmsg=on root=/dev/vda rw init=/init androidboot.hardware=ranchu"
fi
CMDLINE="$CMDLINE user_debug=31"
test -n "$SYSTEM_IMAGE" && test -s "$SYSTEM_IMAGE"
test -n "$INITRAMFS" && test -s "$INITRAMFS"
test -n "$DATA_IMAGE"

swift build --package-path "$ROOT/ios/AEmulatorCore" --product SnapshotTool >/dev/null
if [ ! -s "$DATA_IMAGE" ] || [ "$(stat -c%s "$DATA_IMAGE" 2>/dev/null || echo 0)" -lt 1048576 ]; then
    "$ROOT/ios/AEmulatorCore/.build/debug/SnapshotTool" data "$DATA_IMAGE" 67108864
fi
SNAP="$WORK/snapshots/data.qcow2"
"$ROOT/ios/AEmulatorCore/.build/debug/SnapshotTool" overlay "$DATA_IMAGE" "$SNAP"
qemu-img info "$SNAP" | tee "$WORK/qcow2-info.txt"

COMMON=(
    qemu-system-aarch64
    -machine virt,highmem=off -cpu cortex-a15
    -accel tcg,thread=multi,tb-size=128 -smp 1 -m 1024
    -rtc clock=host -nodefaults -vga none -display none -vnc 127.0.0.1:1 -monitor none -no-reboot
    -device virtio-gpu-pci,id=video0 -device qemu-xhci -device usb-tablet
    -drive "file=$SYSTEM_IMAGE,if=none,id=system,format=raw,readonly=on"
    -device virtio-blk-pci,drive=system
    -drive "file=$SNAP,if=none,id=data,format=qcow2"
    -device virtio-blk-pci,drive=data
    -kernel "$KERNEL" -initrd "$INITRAMFS" -append "$CMDLINE"
)

rm -rf "$WORK/first" "$WORK/resume"
mkdir -p "$WORK/first" "$WORK/resume"
SAVE_AFTER="launcher"
if [ "$FIXTURE" = "synthetic-cwm" ]; then SAVE_AFTER="first_frame"; fi
python3 "$ROOT/scripts/fastboot_probe.py" \
    --work "$WORK/first" --qmp-port 4791 --serial "$WORK/first/serial.log" \
    --timeout "${AEMU_BENCH_TIMEOUT:-120}" --savevm --savevm-after "$SAVE_AFTER" -- "${COMMON[@]}"
cp "$WORK/first/report.json" "$WORK/first-report.json"

python3 "$ROOT/scripts/fastboot_probe.py" \
    --work "$WORK/resume" --qmp-port 4792 --serial "$WORK/resume/serial.log" \
    --timeout 8 --loadvm -- \
    "${COMMON[@]}" -loadvm aemu-booted
cp "$WORK/resume/report.json" "$WORK/resume-report.json"

python3 - "$WORK" "$FIXTURE" <<'PY'
import json, sys
from pathlib import Path
work = Path(sys.argv[1])
first = json.loads((work / "first-report.json").read_text())
resume = json.loads((work / "resume-report.json").read_text())
summary = {
    "fixture": sys.argv[2],
    "fixture_note": "synthetic fixture" if sys.argv[2] == "synthetic-cwm" else "caller-provided ROM",
    "time_to_each_phase_seconds": first["phases"],
    "time_to_first_valid_frame_seconds": first["first_valid_frame_seconds"],
    "time_to_boot_completed_seconds": first["boot_completed_seconds"],
    "snapshot_saved": first["snapshot_saved"],
    "snapshot_resume_first_frame_seconds": resume["first_valid_frame_seconds"],
    "snapshot_resume_elapsed_seconds": resume["elapsed_seconds"],
    "first_error": first["error"],
    "resume_error": resume["error"],
}
(work / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps(summary, indent=2))
if not first["snapshot_saved"] or resume["error"] is not None:
    raise SystemExit("benchmark did not save and resume a snapshot")
if first["first_valid_frame_seconds"] is None:
    raise SystemExit("benchmark saw no valid guest frame before snapshot")
if resume["first_valid_frame_seconds"] is None:
    raise SystemExit("snapshot resume produced no valid guest frame")
PY

test -s "$WORK/summary.json"
