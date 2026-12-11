#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
for config in "$ROOT"/compat/kernel-configs/*.config; do
    name="$(basename "$config")"
    for required in CONFIG_ANDROID_BINDER_IPC CONFIG_VIRTIO_BLK CONFIG_VIRTIO_GPU CONFIG_EXT4_FS CONFIG_SECURITY_SELINUX; do
        if ! grep -q "^$required=y" "$config"; then
            echo "$name: missing $required=y" >&2
            fail=1
        fi
    done
    case "$name" in
        arm32-*)
            # Old bionic uses the fixed kuser helper page, SWP emulation and
            # the ARM EABI syscall path. Keep every arm32 fragment compatible
            # with ARMv6-era ROMs; CONFIG_CP15_BARRIER_EMULATION and
            # CONFIG_SETEND_EMULATION are arm64-only in Linux.
            for required in CONFIG_KUSER_HELPERS CONFIG_OABI_COMPAT CONFIG_AEABI \
                            CONFIG_ARM_THUMB CONFIG_CPU_V6 CONFIG_CPU_V7 \
                            CONFIG_VFP CONFIG_VFPv3 CONFIG_NEON CONFIG_SWP_EMULATE \
                            CONFIG_COMPAT_BRK CONFIG_USELIB CONFIG_DEBUG_USER; do
                if ! grep -q "^$required=y" "$config"; then
                    echo "$name: missing $required=y" >&2
                    fail=1
                fi
            done
            ;;
    esac
done
if [ "$fail" -ne 0 ]; then exit 1; fi
echo "compat kernel fragments OK"
