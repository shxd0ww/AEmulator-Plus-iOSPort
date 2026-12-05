#!/usr/bin/env bash
# Probe whether QEMU 8.2.4 + the AEmulator patches can be configured for an
# iOS arm64 host. This is an experiment, not the final build script.
set -u

UPSTREAM="${AEMULATOR_UPSTREAM:?set AEMULATOR_UPSTREAM to the AEmulator-Plus checkout}"
WORK="${RUNNER_TEMP:-/tmp}/aemu-qemu-ios"
QEMU_VER=8.2.4
QEMU_SHA=ecf5537feab92641b99d7482f551f2195d3a5bd34acef9d52bfbff353a607397
ARCHIVE="$WORK/qemu-$QEMU_VER.tar.xz"
SRC="$WORK/qemu-$QEMU_VER"

mkdir -p "$WORK"
if [ ! -f "$ARCHIVE" ]; then
    curl -fsSL "https://download.qemu.org/qemu-$QEMU_VER.tar.xz" -o "$ARCHIVE" || exit 1
fi
GOT=$(shasum -a 256 "$ARCHIVE" 2>/dev/null | cut -d' ' -f1)
[ "$GOT" = "$QEMU_SHA" ] || { echo "QEMU archive checksum mismatch: $GOT" >&2; exit 1; }

if [ ! -d "$SRC" ]; then
    tar xf "$ARCHIVE" -C "$WORK"
    cd "$SRC" || exit 1
    for p in "$UPSTREAM"/qemu-x86/qemu/patches/*.patch; do
        [ -e "$p" ] || continue
        if ! patch -p1 -N < "$p" >/dev/null 2>&1; then
            # The probe continues so the host-configure error is still visible;
            # a failed patch is recorded and is a separate blocker.
            echo "patch failed (continuing): $(basename "$p")" >&2
        fi
    done
fi

if ! python3 -c 'import distlib' >/dev/null 2>&1; then
    python3 -m pip install --break-system-packages distlib >/dev/null 2>&1 \
        || python3 -m pip install --user distlib >/dev/null 2>&1 \
        || true
fi
python3 -c 'import distlib; print("distlib:", distlib.__version__)' 2>/dev/null || true

command -v xcrun >/dev/null 2>&1 || { echo "no xcrun: this probe needs macOS + Xcode" >&2; exit 1; }
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC=$(xcrun --sdk iphoneos --find clang)
CFLAGS="-isysroot $SDK -target arm64-apple-ios14.0 -miphoneos-version-min=14.0"
mkdir -p "$SRC/build-ios-probe"
cd "$SRC/build-ios-probe" || exit 1

echo "== configure for iOS arm64 =="
"$SRC/configure" \
    --enable-linux-user \
    --target-list=arm-linux-user \
    --disable-system \
    --disable-tools \
    --disable-docs \
    --disable-guest-agent \
    --without-default-features \
    --disable-werror \
    --cc="$CC" \
    --extra-cflags="$CFLAGS" \
    --extra-ldflags="$CFLAGS" 2>&1 | tee configure.log
exit "${PIPESTATUS[0]}"
