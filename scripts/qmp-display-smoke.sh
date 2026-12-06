#!/usr/bin/env bash
# Kept as the historical QMP entry point, now backed by the pixel classifier.
# A non-black pixel count is not enough: QEMU's "Guest has not initialized the
# display (yet)." surface has more than 1000 non-black pixels.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/qmp-smoke"
rm -rf "$WORK"
mkdir -p "$WORK"

WORK_ROOT="$WORK" AEMU_CACHE="$WORK/cache" bash "$ROOT/scripts/display-proof.sh" control-x86

FRAME="$(find "$WORK/control-x86" -name 't030-*.ppm' | sort | tail -1)"
test -s "$FRAME"
cp "$FRAME" "$WORK/screen-final.ppm"
echo "QMP display OK: $(basename "$FRAME")"
