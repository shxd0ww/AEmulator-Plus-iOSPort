#!/usr/bin/env bash
# Builds libaemu_ios.a for macOS arm64 (test host) or iOS arm64.
#
#   ./scripts/build-aemu-ios.sh macos
#   ./scripts/build-aemu-ios.sh ios
#
# The Unicorn source is fetched at a pinned tag; the result is a static
# library linked into the app. No code is downloaded at runtime.
set -euo pipefail

TARGET="${1:-macos}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${AEMU_BUILD_DIR:-$ROOT/build/aemu-$TARGET}"
UNICORN_TAG=2.1.2
UNICORN="$WORK/unicorn"
BUILD="$WORK/unicorn-build"
OUT="$WORK/out"

mkdir -p "$WORK" "$OUT"
if [ ! -d "$UNICORN/.git" ]; then
    git clone --depth 1 --branch "$UNICORN_TAG" https://github.com/unicorn-engine/unicorn.git "$UNICORN"
fi

# Xcode's SDK already provides __int128_t; Unicorn's fallback typedef clashes on iOS.
patch -d "$UNICORN" -p1 -N < "$ROOT/native/ios_linux_abi/patches/unicorn-ios-int128.patch" >/dev/null 2>&1 || true
patch -d "$UNICORN" -p1 -N < "$ROOT/native/ios_linux_abi/patches/unicorn-ios-cmake.patch" >/dev/null 2>&1 || true

COMMON=(
    -DUNICORN_ARCH=arm
    -DUNICORN_BUILD_TESTS=OFF
    -DBUILD_SHARED_LIBS=OFF
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_C_FLAGS="-I$BUILD/arm-softmmu -DCONFIG_POSIX=1 -DCONFIG_POSIX_MEMALIGN=1"
)
if [ "$TARGET" = "ios" ]; then
    # QEMU's configure runs a link test before CMake applies its target flags;
    # a compiler wrapper makes that test use the iPhoneOS SDK and arm64.
    CC_WRAPPER="$WORK/ios-clang"
    printf '#!/bin/sh\nexec xcrun --sdk iphoneos clang -target arm64-apple-ios14.0 "$@"\n' > "$CC_WRAPPER"
    chmod +x "$CC_WRAPPER"
    cmake -S "$UNICORN" -B "$BUILD" -G Xcode \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
        -DCMAKE_OSX_SYSROOT=iphoneos \
        -DCMAKE_C_COMPILER="$CC_WRAPPER" \
        -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
        "${COMMON[@]}"
    cmake --build "$BUILD" --config Release
    SDK=iphoneos
    MIN=14.0
else
    MACOS_ARCH="$(uname -m)"
    cmake -S "$UNICORN" -B "$BUILD" -G Ninja \
        -DCMAKE_OSX_ARCHITECTURES="$MACOS_ARCH" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 \
        "${COMMON[@]}"
    cmake --build "$BUILD"
    SDK=macosx
    MIN=11.0
fi

SYSROOT="$(xcrun --sdk "$SDK" --show-sdk-path)"
CC="$(xcrun --sdk "$SDK" --find clang)"
if [ "$TARGET" = "ios" ]; then
    CFLAGS=(-isysroot "$SYSROOT" -target arm64-apple-ios14.0 -O2 -fPIC)
else
    CFLAGS=(-isysroot "$SYSROOT" -target "$(uname -m)-apple-macos11.0" -O2 -fPIC)
fi

"$CC" "${CFLAGS[@]}" -I"$UNICORN/include" -c "$ROOT/native/ios_linux_abi/aemu_ios.c" -o "$OUT/aemu_ios.o"

# The three archives are produced by Unicorn's CMake build. libtool is the
# macOS/iOS static-archive tool and preserves all object files.
ARCHIVES=(
    "$BUILD/libunicorn.a"
    "$BUILD/libarm-softmmu.a"
    "$BUILD/libunicorn-common.a"
)
for archive in "${ARCHIVES[@]}"; do
    [ -f "$archive" ] || { echo "missing $archive" >&2; exit 1; }
done
libtool -static -o "$OUT/libaemu_ios.a" "$OUT/aemu_ios.o" "${ARCHIVES[@]}"
mkdir -p "$OUT/include"
cp "$ROOT/native/ios_linux_abi/aemu_ios.h" "$OUT/include/"
cp -R "$UNICORN/include/unicorn" "$OUT/include/"
echo "built $OUT/libaemu_ios.a"

if [ "$TARGET" = "macos" ]; then
    "$CC" "${CFLAGS[@]}" -I"$ROOT/native/ios_linux_abi" \
        "$ROOT/native/ios_linux_abi/tests/aemu_test.c" \
        "$OUT/libaemu_ios.a" -lpthread -lm -o "$OUT/aemu_test"
    "$OUT/aemu_test" "$ROOT/native/ios_linux_abi/tests/hello_arm.elf"
fi
