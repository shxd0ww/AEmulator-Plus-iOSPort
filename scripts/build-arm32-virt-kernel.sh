#!/usr/bin/env bash
# Build the generic ARMv7 QEMU-virt kernel and Alpine probe initramfs that the
# iOS app bundles. The vendor kernel from an imported ROM is never booted.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="${ARM32_KERNEL_SOURCE:-$ROOT/build/linux-arm32-5.10}"
RESOURCES="$ROOT/ios/QemuProbe/Resources"
CROSS="${CROSS_COMPILE:-arm-linux-gnueabihf-}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"

if [ ! -d "$SOURCE/.git" ]; then
    mkdir -p "$(dirname "$SOURCE")"
    git clone --depth 1 -b android12-5.10-lts \
        https://android.googlesource.com/kernel/common "$SOURCE"
fi

mkdir -p "$RESOURCES"
cd "$SOURCE"
make ARCH=arm CROSS_COMPILE="$CROSS" multi_v7_defconfig
./scripts/kconfig/merge_config.sh -m .config "$ROOT/compat/kernel-configs/arm32-5.10.config"
./scripts/config --disable HIGHMEM
make ARCH=arm CROSS_COMPILE="$CROSS" olddefconfig
make ARCH=arm CROSS_COMPILE="$CROSS" -j"$JOBS" zImage

cp arch/arm/boot/zImage "$RESOURCES/vmlinuz-arm32"
echo "kernel: $RESOURCES/vmlinuz-arm32 ($(stat -c%s "$RESOURCES/vmlinuz-arm32") bytes)"

"$ROOT/scripts/build-arm32-probe.sh"
