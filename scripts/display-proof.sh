#!/usr/bin/env bash
# Pixel-level display proof. Every positive run must end with a valid guest
# frame; the negative run must be rejected as a QEMU placeholder.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_ROOT="${WORK_ROOT:-${RUNNER_TEMP:-/tmp}/aemu-display}"
CACHE="${AEMU_CACHE:-$WORK_ROOT/cache}"
mkdir -p "$WORK_ROOT" "$CACHE"
QEMU_X86="${QEMU_X86:-qemu-system-x86_64}"
QEMU_ARM="${QEMU_ARM:-qemu-system-aarch64}"
ANDROID_ISO_URL="${ANDROID_X86_ISO_URL:-https://archive.org/download/android-x86-4.4-r5/android-x86-4.4-r5.iso}"
ALPINE_ARM_ISO_URL="${ALPINE_ARM_ISO_URL:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/aarch64/alpine-virt-3.20.3-aarch64.iso}"

ensure_x86_kernel() {
    [ -s "$CACHE/vmlinuz-x86_64" ] || curl -L --fail --retry 3 --max-time 300 \
        -o "$CACHE/vmlinuz-x86_64" "https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/netboot/vmlinuz-virt"
    [ -s "$CACHE/initramfs-x86_64" ] || curl -L --fail --retry 3 --max-time 300 \
        -o "$CACHE/initramfs-x86_64" "https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/netboot/initramfs-virt"
}

ensure_arm_kernel() {
    [ -s "$CACHE/vmlinuz-aarch64" ] || curl -L --fail --retry 3 --max-time 300 \
        -o "$CACHE/vmlinuz-aarch64" "https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/aarch64/netboot/vmlinuz-virt"
    [ -s "$CACHE/initramfs-aarch64" ] || curl -L --fail --retry 3 --max-time 300 \
        -o "$CACHE/initramfs-aarch64" "https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/aarch64/netboot/initramfs-virt"
}

control_aarch64() {
    ensure_arm_kernel
    python3 "$ROOT/scripts/display_probe.py" \
        --guest alpine-aarch64-control --work "$WORK_ROOT/control-aarch64" \
        --qmp-port "${QMP_PORT:-4710}" --times 1,2,3,5,15,30 --serial --expect valid -- \
        "$QEMU_ARM" -machine virt,gic-version=3 -accel tcg,thread=multi -cpu max \
        -smp 2 -m 1024 -nodefaults -display none -vnc 127.0.0.1:1 \
        -device virtio-gpu-pci,id=video0 -device qemu-xhci -device usb-tablet \
        -device virtio-rng-pci -monitor none -no-reboot \
        -kernel "$CACHE/vmlinuz-aarch64" -initrd "$CACHE/initramfs-aarch64" \
        -append "console=tty0 console=ttyAMA0 panic=-1"
}

control_x86() {
    ensure_x86_kernel
    python3 "$ROOT/scripts/display_probe.py" \
        --guest alpine-x86_64-control --work "$WORK_ROOT/control-x86" \
        --qmp-port "${QMP_PORT:-4720}" --times 5,15,30 --serial --expect valid -- \
        "$QEMU_X86" -machine pc -accel tcg,thread=multi -smp 2 -cpu max -m 1024 \
        -nodefaults -display none -vnc 127.0.0.1:2 -device VGA,id=video0 \
        -device qemu-xhci -device usb-tablet -monitor none -no-reboot \
        -kernel "$CACHE/vmlinuz-x86_64" -initrd "$CACHE/initramfs-x86_64" \
        -append "console=tty0 console=ttyS0 panic=-1"
}

negative() {
    python3 "$ROOT/scripts/display_probe.py" \
        --guest qemu-placeholder-control --work "$WORK_ROOT/negative" \
        --qmp-port "${QMP_PORT:-4730}" --times 3 --expect valid -- \
        "$QEMU_X86" -machine pc -accel tcg -m 128 -nodefaults -display none \
        -vnc 127.0.0.1:21 -device VGA,id=video0 -monitor none -no-reboot -S \
        && { echo "negative gate unexpectedly passed a placeholder" >&2; exit 1; } || true
    python3 - "$WORK_ROOT/negative/run-01/report.json" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
assert report["any_placeholder"], report
assert not report["passed"], report
print("placeholder rejected:", report["frames"][0]["reason"])
PY
}

cold_boots() {
    ensure_arm_kernel
    python3 "$ROOT/scripts/display_probe.py" \
        --guest alpine-aarch64-cold-boots --work "$WORK_ROOT/cold-boots" \
        --qmp-port "${QMP_PORT:-4740}" --times 10 --repeat 20 --expect valid -- \
        "$QEMU_ARM" -machine virt,gic-version=3 -accel tcg,thread=multi -cpu max \
        -smp 2 -m 1024 -nodefaults -display none -vnc 127.0.0.1:6 \
        -device virtio-gpu-pci,id=video0 -device qemu-xhci -device usb-tablet \
        -device virtio-rng-pci -monitor none -no-reboot \
        -kernel "$CACHE/vmlinuz-aarch64" -initrd "$CACHE/initramfs-aarch64" \
        -append "console=tty0 console=ttyAMA0 panic=-1"
}

android() {
    if [ ! -s "$CACHE/android-x86-4.4-r5.iso" ]; then
        curl -L --fail --retry 3 --max-time 1200 -o "$CACHE/android-x86-4.4-r5.iso" "$ANDROID_ISO_URL"
    fi
    test -s "$CACHE/android-x86-4.4-r5.iso"
    python3 "$ROOT/scripts/display_probe.py" \
        --guest android-x86-4.4-r5-iso --work "$WORK_ROOT/android" \
        --qmp-port "${QMP_PORT:-4750}" --times 5,8,15,60,120,180 --keys 8:ret \
        --serial --expect valid -- \
        "$QEMU_X86" -machine pc -accel tcg,thread=multi -smp 2 -cpu max -m 2048 \
        -nodefaults -display none -vnc 127.0.0.1:3 -device VGA,id=video0 \
        -device qemu-xhci -device usb-tablet -monitor none -no-reboot \
        -cdrom "$CACHE/android-x86-4.4-r5.iso" -boot d
}

uefi() {
    if [ ! -s "$CACHE/alpine-virt-aarch64.iso" ]; then
        curl -L --fail --retry 3 --max-time 600 -o "$CACHE/alpine-virt-aarch64.iso" "$ALPINE_ARM_ISO_URL"
    fi
    test -s "$CACHE/alpine-virt-aarch64.iso"
    FIRMWARE="${AAVMF_CODE:-/usr/share/AAVMF/AAVMF_CODE.fd}"
    test -s "$FIRMWARE"
    python3 "$ROOT/scripts/display_probe.py" \
        --guest alpine-aarch64-uefi-ramfb --work "$WORK_ROOT/uefi" \
        --qmp-port "${QMP_PORT:-4760}" --times 10,30,60,120,180,240 --serial --expect valid -- \
        "$QEMU_ARM" -machine virt,gic-version=3 -accel tcg,thread=multi -cpu max \
        -smp 2 -m 2048 -nodefaults -display none -vnc 127.0.0.1:5 \
        -device ramfb -device qemu-xhci -device usb-kbd -device usb-tablet \
        -bios "$FIRMWARE" -cdrom "$CACHE/alpine-virt-aarch64.iso" -boot d \
        -monitor none -no-reboot
}

imported() {
    WORK_ROOT="$WORK_ROOT" AEMU_CACHE="$CACHE" SWIFT_BIN="${SWIFT_BIN:-}" \
        bash "$ROOT/scripts/imported-display-proof.sh"
}

case "${1:-}" in
    control-aarch64) control_aarch64 ;;
    control-x86) control_x86 ;;
    negative) negative ;;
    cold-boots) cold_boots ;;
    android) android ;;
    uefi) uefi ;;
    imported) imported ;;
    all)
        control_aarch64
        control_x86
        negative
        cold_boots
        imported
        android
        uefi
        ;;
    *) echo "usage: $0 {control-aarch64|control-x86|negative|cold-boots|android|uefi|imported|all}" >&2; exit 2 ;;
esac
