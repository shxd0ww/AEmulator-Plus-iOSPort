#!/usr/bin/env bash
# Build the generic ARMv7 QEMU-virt kernel and Alpine probe initramfs that the
# iOS app bundles. The vendor kernel from an imported ROM is never booted.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="${ARM32_KERNEL_SOURCE:-$ROOT/build/linux-arm32-4.19}"
RESOURCES="$ROOT/ios/QemuProbe/Resources"
CROSS="${CROSS_COMPILE:-arm-linux-gnueabihf-}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"

if [ ! -d "$SOURCE/.git" ]; then
    mkdir -p "$(dirname "$SOURCE")"
    git clone --depth 1 -b linux-4.19.y \
        https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git "$SOURCE"
fi

mkdir -p "$RESOURCES"
cd "$SOURCE"
make ARCH=arm CROSS_COMPILE="$CROSS" multi_v7_defconfig
# 32-bit Android userland expects the 32-bit binder ABI; the upstream tree
# only defines it when the build system passes it explicitly.
if [ -f drivers/android/Makefile ] && ! grep -q BINDER_IPC_32BIT drivers/android/Makefile; then
    printf 'ifeq ($(CONFIG_64BIT),)\nccflags-y += -DBINDER_IPC_32BIT\nendif\n' >> drivers/android/Makefile
fi
./scripts/kconfig/merge_config.sh -m .config "$ROOT/compat/kernel-configs/arm32-4.19.config"
python3 "$ROOT/scripts/patch-arm32-fbdev.py" "$SOURCE"
./scripts/config --disable HIGHMEM
make ARCH=arm CROSS_COMPILE="$CROSS" olddefconfig
# Host OpenSSL headers are not required to boot Android. The system trusted
# keyring only builds the certificate helper, so disable it for hermetic CI.
./scripts/config --disable SYSTEM_TRUSTED_KEYRING
make ARCH=arm CROSS_COMPILE="$CROSS" -j"$JOBS" zImage

cp arch/arm/boot/zImage "$RESOURCES/vmlinuz-arm32"
echo "kernel: $RESOURCES/vmlinuz-arm32 ($(stat -c%s "$RESOURCES/vmlinuz-arm32") bytes)"

"$ROOT/scripts/build-arm32-probe.sh"
