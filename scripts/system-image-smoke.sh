#!/usr/bin/env bash
# Build a real ext2 image from a directory tree and ask e2fsck to validate it.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${RUNNER_TEMP:-/tmp}/system-image-smoke"
rm -rf "$OUT"
mkdir -p "$OUT"
swift run --package-path "$ROOT/ios/AEmulatorCore" SystemImageTool \
    "$ROOT/ios/AEmulatorCore/Tests/AEmulatorCoreTests/Fixtures/system-tree" \
    "$OUT/system.img"
e2fsck -fn "$OUT/system.img"
debugfs -R 'stat /bin/hello' "$OUT/system.img" 2>&1 | grep -E 'Mode|Size'
echo "system image smoke: OK"
