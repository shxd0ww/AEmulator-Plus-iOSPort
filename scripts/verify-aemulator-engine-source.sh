#!/usr/bin/env bash
# Verifies that an AEmulator Plus checkout contains the user-mode engine sources
# this port is allowed to use. It deliberately rejects a UTM-only engine tree.
set -u

UPSTREAM="${AEMULATOR_UPSTREAM:-/tmp/upstream}"
fail=0

check_file() {
    if [ ! -f "$UPSTREAM/$1" ]; then
        echo "missing: $1" >&2
        fail=1
    fi
}

check_dir() {
    if [ ! -d "$UPSTREAM/$1" ]; then
        echo "missing directory: $1" >&2
        fail=1
    fi
}

check_dir "qemu-x86/qemu/patches"
check_dir "qemu-x86/qemu/src"
check_dir "native/guest64"
check_file "qemu-x86/qemu/build-android.sh"
check_file "qemu-x86/qemu/src/guest_binder.c"
check_file "native/guest64/build.sh"
check_file "native/guest64/37/run64.c"
check_file "app/src/main/java/app/aemu/core/GuestRunner.kt"

if [ -f "$UPSTREAM/qemu-x86/qemu/build-android.sh" ]; then
    grep -q -- "arm-linux-user" "$UPSTREAM/qemu-x86/qemu/build-android.sh" || {
        echo "build-android.sh is not an arm-linux-user build" >&2
        fail=1
    }
    grep -q -- "--disable-system" "$UPSTREAM/qemu-x86/qemu/build-android.sh" || {
        echo "build-android.sh unexpectedly enables full-system QEMU" >&2
        fail=1
    }
fi

PATCHES=$(find "$UPSTREAM/qemu-x86/qemu/patches" -maxdepth 1 -name '*.patch' 2>/dev/null | wc -l | tr -d ' ')
if [ "$PATCHES" -lt 90 ]; then
    echo "expected at least 90 AEmulator QEMU patches, found $PATCHES" >&2
    fail=1
fi

if [ "$fail" -ne 0 ]; then
    echo "AEmulator engine source contract FAILED" >&2
    exit 1
fi

echo "AEmulator engine source contract OK"
echo "  patches: $PATCHES"
echo "  user-mode build: arm-linux-user"
echo "  native engine: native/guest64"
