#!/usr/bin/env bash
# Boots a real kernel with QEMU's VNC display, captures the framebuffer with
# a real RFB client, and fails if the screen is blank.
set -euo pipefail

WORK="$(mktemp -d)"
PID=""
cleanup() {
    if [ -n "$PID" ]; then
        kill "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

BASE="${KERNEL_BASE:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/netboot}"

command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "qemu-system-x86_64 is not installed" >&2
    exit 1
}
python3 -c "import vncdotool, PIL" >/dev/null 2>&1 || {
    echo "vncdotool and pillow are required" >&2
    exit 1
}

curl -L --fail --retry 3 --max-time 300 -o "$WORK/vmlinuz" "$BASE/vmlinuz-virt"
curl -L --fail --retry 3 --max-time 300 -o "$WORK/initramfs" "$BASE/initramfs-virt"

qemu-system-x86_64 \
    -machine pc \
    -accel tcg,thread=multi \
    -m 512 \
    -vga std \
    -display none \
    -vnc 127.0.0.1:0 \
    -monitor none \
    -no-reboot \
    -serial "file:$WORK/serial.log" \
    -kernel "$WORK/vmlinuz" \
    -initrd "$WORK/initramfs" \
    -append "console=tty0 console=ttyS0 panic=-1" &
PID=$!

for _ in $(seq 1 90); do
    if grep -q "Linux version" "$WORK/serial.log" 2>/dev/null; then
        break
    fi
    sleep 1
done

python3 - <<'PY'
import socket
import sys
import time

deadline = time.time() + 20
while time.time() < deadline:
    try:
        with socket.create_connection(("127.0.0.1", 5900), timeout=1):
            sys.exit(0)
    except OSError:
        time.sleep(0.5)
sys.exit("VNC port 5900 did not open")
PY

sleep 2
python3 - "$WORK/screen.png" <<'PY'
import sys
from vncdotool import api

client = api.connect("127.0.0.1::5900")
client.captureScreen(sys.argv[1])
client.disconnect()
PY

# This probe proves the VNC/RFB path, not Android UI. Alpine has no Android
# launcher, so a real kernel console is the expected guest-drawn frame.
# check-frame.py still rejects blank, uniform, placeholder and low-information
# frames. The Android display proof keeps the strict valid-UI requirement.
python3 "$(cd "$(dirname "$0")" && pwd)/check-frame.py" --allow-console "$WORK/screen.png"

echo "display smoke OK"
