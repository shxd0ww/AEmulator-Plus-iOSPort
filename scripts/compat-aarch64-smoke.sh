#!/usr/bin/env bash
# Boots an open aarch64 Linux kernel through the aarch64 virt profile and
# captures the virtio-gpu framebuffer through QMP. This proves the profile's
# machine/CPU/GIC/display arguments; it is not an Android boot claim.
set -euo pipefail

WORK="${RUNNER_TEMP:-/tmp}/compat-aarch64-smoke"
rm -rf "$WORK"
mkdir -p "$WORK"
PID=""
cleanup() {
    if [ -n "$PID" ]; then
        kill "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

BASE="${AARCH64_KERNEL_BASE:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/aarch64/netboot}"
command -v qemu-system-aarch64 >/dev/null 2>&1 || {
    echo "qemu-system-aarch64 is not installed" >&2
    exit 1
}

curl -L --fail --retry 3 --max-time 300 -o "$WORK/vmlinuz" "$BASE/vmlinuz-virt"
curl -L --fail --retry 3 --max-time 300 -o "$WORK/initramfs" "$BASE/initramfs-virt"

qemu-system-aarch64 \
    -machine virt,gic-version=3 \
    -accel tcg,thread=multi \
    -cpu max \
    -smp 2 \
    -m 1024 \
    -nodefaults \
    -device virtio-gpu-pci,id=video0 \
    -device qemu-xhci \
    -device usb-tablet \
    -device virtio-rng-pci \
    -display none \
    -vnc 127.0.0.1:0 \
    -qmp tcp:127.0.0.1:4447,server=on,wait=off \
    -serial "file:$WORK/serial.log" \
    -monitor none \
    -no-reboot \
    -kernel "$WORK/vmlinuz" \
    -initrd "$WORK/initramfs" \
    -append "console=ttyAMA0 console=tty0 panic=-1" &
PID=$!

python3 - "$WORK" <<'PY'
import json
import os
import socket
import sys
import time

work = sys.argv[1]
path = os.path.join(work, "screen.ppm")


def read_line(sock, buffer):
    while b"\n" not in buffer:
        chunk = sock.recv(65536)
        if not chunk:
            raise RuntimeError("QMP connection closed")
        buffer += chunk
    line, _, buffer = buffer.partition(b"\n")
    return line, buffer


def command(sock, buffer, name, arguments=None):
    payload = {"execute": name}
    if arguments is not None:
        payload["arguments"] = arguments
    sock.sendall(json.dumps(payload).encode() + b"\n")
    while True:
        line, buffer = read_line(sock, buffer)
        message = json.loads(line)
        if "return" in message or "error" in message:
            return message, buffer


sock = None
for _ in range(40):
    try:
        sock = socket.create_connection(("127.0.0.1", 4447), timeout=2)
        break
    except OSError:
        time.sleep(1)
if sock is None:
    raise SystemExit("QMP did not start")

buffer = b""
line, buffer = read_line(sock, buffer)
assert "QMP" in json.loads(line)
_, buffer = command(sock, buffer, "qmp_capabilities")

last = None
for _ in range(30):
    time.sleep(2)
    message, buffer = command(sock, buffer, "screendump", {"filename": path, "device": "video0"})
    if "error" in message or not os.path.exists(path) or os.path.getsize(path) == 0:
        continue
    data = open(path, "rb").read()
    if not data.startswith(b"P6"):
        continue
    parts = data.split(b"\n", 3)
    width, height = map(int, parts[1].split())
    pixels = parts[3][: width * height * 3]
    nonblack = sum(1 for i in range(0, len(pixels), 3) if pixels[i] or pixels[i + 1] or pixels[i + 2])
    last = (width, height, nonblack)
    print(f"aarch64 frame {width}x{height} nonblack={nonblack}")
    if nonblack > 1000:
        sock.close()
        raise SystemExit(0)

sock.close()
raise SystemExit(f"aarch64 virtio-gpu stayed black; last={last}")
PY

if [ -x scripts/ppm-to-png.py ]; then
    scripts/ppm-to-png.py "$WORK/screen.ppm" "$WORK/screen.png"
fi
echo "aarch64 virtio-gpu display OK"
