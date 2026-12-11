#!/usr/bin/env bash
# Build one compat kernel from a pinned source tree. Not run by the normal iOS
# CI job; run it locally or in a dedicated kernel job.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAMILY="${1:-arm64-5.15}"
CONFIG="$ROOT/compat/kernel-configs/$FAMILY.config"
OUT="${OUT:-$ROOT/build/compat-kernel-$FAMILY}"
SRC="${KERNEL_SRC:-$ROOT/build/linux-$FAMILY}"
REF="${KERNEL_REF:-v6.1}"

test -f "$CONFIG" || { echo "unknown family: $FAMILY" >&2; exit 2; }
command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1 || {
    echo "cross compiler ${CROSS_COMPILE}gcc is not installed" >&2
    exit 2
}

if [ ! -d "$SRC" ]; then
    git clone --depth 1 --branch "$REF" https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git "$SRC"
fi

case "$FAMILY" in
    arm64-*) ARCH=arm64; IMAGE=arch/arm64/boot/Image ;;
    arm32-*) ARCH=arm; IMAGE=arch/arm/boot/zImage ;;
    x86_64-*) ARCH=x86_64; IMAGE=arch/x86/boot/bzImage ;;
    *) echo "unknown family: $FAMILY" >&2; exit 2 ;;
esac

make -C "$SRC" ARCH="$ARCH" defconfig
"$SRC/scripts/kconfig/merge_config.sh" -m "$SRC/.config" "$CONFIG"
make -C "$SRC" ARCH="$ARCH" CROSS_COMPILE="${CROSS_COMPILE}" -j"$(nproc)" "$IMAGE"
mkdir -p "$OUT"
cp "$SRC/$IMAGE" "$OUT/kernel"
echo "kernel written to $OUT/kernel"
