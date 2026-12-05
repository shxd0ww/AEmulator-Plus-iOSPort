#!/usr/bin/env bash
# Boots a real Linux kernel with the same QEMU arguments the iOS probe uses
# and fails unless the serial log contains the kernel banner.
set -euo pipefail

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BASE="${KERNEL_BASE:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/netboot}"

command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "qemu-system-x86_64 is not installed" >&2
    exit 1
}

curl -L --fail --retry 3 --max-time 300 -o "$WORK/vmlinuz" "$BASE/vmlinuz-virt"
curl -L --fail --retry 3 --max-time 300 -o "$WORK/initramfs" "$BASE/initramfs-virt"

qemu-system-x86_64 \
    -machine pc \
    -accel tcg,thread=multi \
    -m 512 \
    -nodefaults \
    -display none \
    -serial "file:$WORK/serial.log" \
    -monitor none \
    -no-reboot \
    -kernel "$WORK/vmlinuz" \
    -initrd "$WORK/initramfs" \
    -append "console=ttyS0 panic=-1" &
PID=$!

for _ in $(seq 1 90); do
    if grep -q "Linux version" "$WORK/serial.log" 2>/dev/null; then
        break
    fi
    sleep 1
done

kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true

if ! grep -q "Linux version" "$WORK/serial.log" 2>/dev/null; then
    echo "serial boot did not reach the kernel banner" >&2
    tail -60 "$WORK/serial.log" 2>/dev/null || true
    exit 1
fi

echo "serial boot OK:"
grep -m1 "Linux version" "$WORK/serial.log"
