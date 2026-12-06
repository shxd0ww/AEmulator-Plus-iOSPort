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
done
if [ "$fail" -ne 0 ]; then exit 1; fi
echo "compat kernel fragments OK"
