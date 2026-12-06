#!/usr/bin/env bash
# Extracts the JIT-less QEMU system frameworks from UTM SE and downloads a
# small Linux kernel for the probe. Nothing here is committed; the probe
# target is device-only because the frameworks are iOS arm64 dylibs.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/ios/QemuProbe"
CACHE="${QEMU_CACHE:-$ROOT/.cache/utm}"
UTM_VERSION="${UTM_VERSION:-v5.0.9-2}"
IPA="${UTM_IPA:-$CACHE/UTM-SE.ipa}"
KERNEL_BASE="${KERNEL_BASE:-https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/netboot}"

mkdir -p "$CACHE" "$DEST/Frameworks" "$DEST/Resources/qemu"

if [ ! -f "$IPA" ]; then
    echo "Downloading UTM SE $UTM_VERSION (this is the JIT-less QEMU build)…"
    curl -L --fail --retry 3 --max-time 900 \
        -o "$IPA" \
        "https://github.com/utmapp/UTM/releases/download/$UTM_VERSION/UTM-SE.ipa"
fi

echo "Extracting the x86_64 QEMU closure…"
rm -rf "$DEST/Frameworks"
mkdir -p "$DEST/Frameworks"
python3 - "$IPA" "$DEST" <<'PY'
import os
import struct
import sys
import zipfile

ipa, dest = sys.argv[1], sys.argv[2]
root = "Payload/UTM SE.app/"
frameworks_prefix = root + "Frameworks/"
archive = zipfile.ZipFile(ipa)

binaries = {}
for name in archive.namelist():
    parts = name.split("/")
    if len(parts) == 5 and parts[3].endswith(".framework") and parts[4] == parts[3][:-10]:
        binaries[parts[3][:-10]] = name


def dependencies(name):
    entry = binaries.get(name)
    if not entry:
        return []
    data = archive.read(entry)
    _, _, _, _, command_count, _, _ = struct.unpack_from("<IIIIIII", data, 0)
    offset = 32
    result = []
    for _ in range(command_count):
        command, size = struct.unpack_from("<II", data, offset)
        if command in (0xC, 0x80000018, 0x8000001F):
            string_offset = struct.unpack_from("<I", data, offset + 8)[0]
            value = data[offset + string_offset:data.find(b"\0", offset + string_offset)]
            value = value.decode("utf-8", "replace")
            if value.startswith("@rpath/") and ".framework/" in value:
                result.append(value.split("/")[1][:-10])
        offset += size
    return result


seen = set()
ordered = []


def walk(name):
    if name in seen or name not in binaries:
        return
    seen.add(name)
    ordered.append(name)
    for dependency in dependencies(name):
        walk(dependency)


for qemu_root in ("qemu-x86_64-softmmu", "qemu-aarch64-softmmu"):
    walk(qemu_root)
    if qemu_root not in seen:
        sys.exit(f"{qemu_root}.framework is not in the IPA")

total = 0
for name in ordered:
    prefix = f"{frameworks_prefix}{name}.framework/"
    for entry in archive.namelist():
        if entry.startswith(prefix) and not entry.endswith("/"):
            relative = entry[len(prefix):]
            target = os.path.join(dest, "Frameworks", f"{name}.framework", relative)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as handle:
                handle.write(archive.read(entry))
    total += archive.getinfo(binaries[name]).file_size

with open(os.path.join(dest, "Frameworks.list"), "w") as handle:
    handle.write("\n".join(ordered) + "\n")

for asset in ("bios.bin", "vgabios.bin"):
    entry = f"{root}qemu/{asset}"
    target = os.path.join(dest, "Resources", "qemu", asset)
    with open(target, "wb") as handle:
        handle.write(archive.read(entry))

for entry in archive.namelist():
    if entry.startswith(f"{root}qemu/keymaps/") and not entry.endswith("/"):
        relative = entry[len(f"{root}qemu/keymaps/"):]
        target = os.path.join(dest, "Resources", "qemu", "keymaps", relative)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as handle:
            handle.write(archive.read(entry))

print(f"frameworks: {len(ordered)} ({total / 1048576:.1f} MB)")
for name in ordered:
    print(f"  {name}")
PY

# UTM's vgabios.bin leaves the VGA scanout inactive in this QEMU build: the
# guest reaches Linux on the serial console while VNC/QMP still see QEMU's
# "Display output is not active." placeholder. Use the tracked SeaBIOS ROMs.
for asset in bios.bin vgabios.bin; do
    if [ -f "$ROOT/third_party/seabios/$asset" ]; then
        cp "$ROOT/third_party/seabios/$asset" "$DEST/Resources/qemu/$asset"
    fi
done
rm -f "$DEST/Resources/qemu/vgabios-stdvga.bin"

if [ ! -f "$DEST/Resources/vmlinuz" ]; then
    echo "Downloading the probe kernel…"
    curl -L --fail --retry 3 --max-time 300 -o "$DEST/Resources/vmlinuz" "$KERNEL_BASE/vmlinuz-virt"
fi
if [ ! -f "$DEST/Resources/initramfs" ]; then
    curl -L --fail --retry 3 --max-time 300 -o "$DEST/Resources/initramfs" "$KERNEL_BASE/initramfs-virt"
fi

echo "Probe assets ready in $DEST"
