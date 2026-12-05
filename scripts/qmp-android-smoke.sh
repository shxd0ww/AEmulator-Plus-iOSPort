#!/usr/bin/env bash
# Boots the real Android-x86 ISO with the app's QMP display path, including
# the xHCI/tablet devices, and fails unless the guest produces a real UI frame.
set -euo pipefail

WORK="${RUNNER_TEMP:-/tmp}/qmp-android-smoke"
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

ISO_URL="${ANDROID_X86_ISO_URL:-https://archive.org/download/android-x86-4.4-r5/android-x86-4.4-r5.iso}"

command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "qemu-system-x86_64 is not installed" >&2
    exit 1
}

curl -L --fail --retry 3 --max-time 900 -o "$WORK/android.iso" "$ISO_URL"
test -s "$WORK/android.iso"

qemu-system-x86_64 \
    -machine pc \
    -accel tcg,thread=multi \
    -smp 2 \
    -cpu max \
    -m 2048 \
    -nodefaults \
    -display none \
    -device VGA,id=video0 \
    -device qemu-xhci \
    -device usb-tablet \
    -qmp tcp:127.0.0.1:4446,server=on,wait=off \
    -serial "file:$WORK/serial.log" \
    -monitor none \
    -no-reboot \
    -cdrom "$WORK/android.iso" \
    -boot d &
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
    colors = set()
    nonblack = 0
    for i in range(0, len(pixels), 3):
        color = pixels[i:i + 3]
        if color != b"\0\0\0":
            nonblack += 1
            if len(colors) < 5000:
                colors.add(color)
    return width, height, nonblack, len(colors)


sock = None
for _ in range(30):
    try:
        sock = socket.create_connection(("127.0.0.1", 4446), timeout=2)
        break
    except OSError:
        time.sleep(1)
if sock is None:
    raise SystemExit("QMP did not start")

buffer = b""
line, buffer = read_line(sock, buffer)
assert "QMP" in json.loads(line)
_, buffer = command(sock, buffer, "qmp_capabilities")

time.sleep(8)
for _ in range(2):
    command(sock, buffer, "send-key", {"keys": [{"type": "qcode", "data": "ret"}]})
    time.sleep(1)

last = None
for attempt in range(24):
    time.sleep(20)
    message, buffer = command(sock, buffer, "screendump", {"filename": path, "device": "video0"})
    if "error" in message:
        print("screendump error", message)
        continue
    if not os.path.exists(path) or os.path.getsize(path) == 0:
        continue
    width, height, nonblack, colors = read_ppm(path)
    last = (width, height, nonblack, colors)
    print(f"android QMP frame {width}x{height} nonblack={nonblack} colors={colors}")
    if width >= 800 and height >= 600 and nonblack > 5000 and colors > 24:
        os.replace(path, os.path.join(work, "screen-final.ppm"))
        sock.close()
        raise SystemExit(0)

sock.close()
raise SystemExit(f"Android did not reach a UI frame; last={last}")
PY

echo "QMP Android display OK"
