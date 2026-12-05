#!/usr/bin/env bash
# Boots the real Android-x86 4.4 ISO with the same QEMU display path the app
# uses, selects the Live CD entry, and captures the VNC framebuffer until the
# GRUB menu is gone and Android's UI is on screen.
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

sleep 8
python3 - "$WORK/menu.png" <<'PY'
import sys
import time

from vncdotool import api

client = None
for _ in range(20):
    try:
        client = api.connect("127.0.0.1::5900")
        break
    except Exception:
        time.sleep(1)
if client is None:
    sys.exit("VNC did not accept a connection")

client.captureScreen(sys.argv[1])

try:
    client.keyPress("enter")
    time.sleep(1)
    client.keyPress("enter")
except Exception as error:
    print("input warning:", error)

client.disconnect()
PY

for attempt in $(seq 1 24); do
    sleep 20

    if ! python3 - "$WORK/screen.png" <<'PY'
import sys
import time

from vncdotool import api

client = None
for _ in range(3):
    try:
        client = api.connect("127.0.0.1::5900")
        break
    except Exception:
        time.sleep(1)
if client is None:
    sys.exit(1)

try:
    client.keyPress("enter")
except Exception:
    pass

client.captureScreen(sys.argv[1])
client.disconnect()
PY
    then
        continue
    fi

    if python3 - "$WORK/menu.png" "$WORK/screen.png" <<'PY'
from PIL import Image, ImageChops
import sys

menu = Image.open(sys.argv[1]).convert("RGB")
screen = Image.open(sys.argv[2]).convert("RGB")

if menu.size != screen.size:
    changed_ratio = 1.0
else:
    difference = ImageChops.difference(menu, screen)
    changed = sum(1 for pixel in difference.getdata() if pixel != (0, 0, 0))
    changed_ratio = changed / (menu.size[0] * menu.size[1])

colors = screen.getcolors(maxcolors=2_000_000) or []
nonblack = sum(count for count, color in colors if color != (0, 0, 0))
print(
    "android screenshot",
    screen.size,
    "colors", len(colors),
    "nonblack", nonblack,
    "changed-from-menu", round(changed_ratio, 3),
)

# The 4.4 GRUB menu is 640x480; Android switches the VGA mode to 800x600.
# Require that mode plus a non-trivial UI and a frame that moved away from
# the menu, so a colorful boot menu cannot pass as Android.
ok = (
    screen.size[0] >= 800
    and screen.size[1] >= 600
    and nonblack > 5_000
    and len(colors) > 24
    and changed_ratio > 0.05
)
sys.exit(0 if ok else 1)
PY
    then
        echo "android boot OK"
        exit 0
    fi
done

echo "android boot did not reach the Android UI" >&2
tail -40 "$WORK/serial.log" 2>/dev/null || true
exit 1
