#!/usr/bin/env bash
# Boots the real Android-x86 4.4 ISO with the same QEMU display path the app
# uses and captures the VNC framebuffer. This is slow under TCG.
set -euo pipefail

WORK="${RUNNER_TEMP:-/tmp}/android-smoke"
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
python3 -c "import vncdotool, PIL" >/dev/null 2>&1 || {
    echo "vncdotool and pillow are required" >&2
    exit 1
}

curl -L --fail --retry 3 --max-time 900 -o "$WORK/android.iso" "$ISO_URL"
test -s "$WORK/android.iso"
ls -lh "$WORK/android.iso"

qemu-system-x86_64 \
    -machine pc \
    -accel tcg,thread=multi \
    -smp 2 \
    -m 2048 \
    -cdrom "$WORK/android.iso" \
    -boot d \
    -vga std \
    -display none \
    -vnc 127.0.0.1:0 \
    -monitor none \
    -no-reboot \
    -serial "file:$WORK/serial.log" &
PID=$!

python3 - <<'PY'
import socket
import sys
import time

deadline = time.time() + 30
while time.time() < deadline:
    try:
        with socket.create_connection(("127.0.0.1", 5900), timeout=1):
            sys.exit(0)
    except OSError:
        time.sleep(0.5)
sys.exit("VNC port 5900 did not open")
PY

python3 - "$WORK/screen.png" <<'PY'
import sys
from vncdotool import api

client = api.connect("127.0.0.1::5900")
try:
    client.keyPress("enter")
except Exception as error:
    print("keyPress skipped:", error)
client.captureScreen(sys.argv[1])
client.disconnect()
PY

for delay in 45 45 60 60 60; do
    sleep "$delay"
    python3 - "$WORK/screen.png" <<'PY'
import sys
from vncdotool import api

client = api.connect("127.0.0.1::5900")
client.captureScreen(sys.argv[1])
client.disconnect()
PY

    if python3 - "$WORK/screen.png" <<'PY'
from PIL import Image
import sys

image = Image.open(sys.argv[1]).convert("RGB")
colors = image.getcolors(maxcolors=2_000_000) or []
nonblack = sum(count for count, color in colors if color != (0, 0, 0))
print("android screenshot", image.size, "colors", len(colors), "nonblack", nonblack)
sys.exit(0 if nonblack > 50_000 and len(colors) > 16 else 1)
PY
    then
        echo "android boot OK"
        exit 0
    fi
done

echo "android boot did not reach a colorful screen" >&2
tail -40 "$WORK/serial.log" 2>/dev/null || true
exit 1
