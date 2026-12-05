#!/usr/bin/env bash
# Boots a real kernel and captures the display through QMP screendump, the
# path the iOS runner now uses instead of the fatal -vnc option.
set -euo pipefail

WORK="${RUNNER_TEMP:-/tmp}/qmp-smoke"
rm -rf "$WORK"
mkdir -p "$WORK"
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
    -device VGA,id=video0 \
    -device qemu-xhci \
    -device usb-tablet \
    -qmp tcp:127.0.0.1:4444,server=on,wait=off \
    -serial "file:$WORK/serial.log" \
    -monitor none \
    -no-reboot \
    -kernel "$WORK/vmlinuz" \
    -initrd "$WORK/initramfs" \
    -append "console=tty0 console=ttyS0 panic=-1" &
PID=$!
trap 'kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true' EXIT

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


def read_ppm(filename):
    data = open(filename, "rb").read()
    index = 0

    def skip():
        nonlocal index
        while index < len(data):
            if data[index:index + 1] == b"#":
                while index < len(data) and data[index:index + 1] != b"\n":
                    index += 1
            elif data[index:index + 1] in b" \t\r\n":
                index += 1
            else:
                return

    def token():
        nonlocal index
        skip()
        start = index
        while index < len(data) and data[index:index + 1] not in b" \t\r\n#":
            index += 1
        return data[start:index].decode("ascii")

    assert token() == "P6"
    width = int(token())
    height = int(token())
    maximum = int(token())
    assert maximum > 0
    if data[index:index + 2] == b"\r\n":
        index += 2
    else:
        index += 1
    pixels = data[index:index + width * height * 3]
    nonblack = sum(
        1 for i in range(0, len(pixels), 3)
        if pixels[i] or pixels[i + 1] or pixels[i + 2]
    )
    return width, height, nonblack


sock = None
for _ in range(30):
    try:
        sock = socket.create_connection(("127.0.0.1", 4444), timeout=2)
        break
    except OSError:
        time.sleep(1)
if sock is None:
    raise SystemExit("QMP did not start")

buffer = b""
line, buffer = read_line(sock, buffer)
greeting = json.loads(line)
assert "QMP" in greeting, greeting
_, buffer = command(sock, buffer, "qmp_capabilities")

result = None
for attempt in range(30):
    message, buffer = command(sock, buffer, "screendump", {"filename": path, "device": "video0"})
    if "error" in message:
        time.sleep(1)
        continue
    if os.path.exists(path) and os.path.getsize(path) > 0:
        width, height, nonblack = read_ppm(path)
        print(f"QMP screen {width}x{height}, nonblack={nonblack}")
        if nonblack > 1000:
            result = (width, height, nonblack)
            break
    time.sleep(1)

sock.close()
if result is None:
    raise SystemExit("QMP screendump stayed black")
print("QMP display OK")
PY

cp "$WORK/screen.ppm" "$WORK/screen-final.ppm" 2>/dev/null || true
