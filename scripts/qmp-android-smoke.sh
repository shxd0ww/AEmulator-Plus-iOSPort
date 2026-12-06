#!/usr/bin/env bash
# Android-x86 QMP smoke, now using the pixel classifier. The old thresholds
# could not distinguish a real launcher from a placeholder; this probe rejects
# placeholder/blank/uniform frames explicitly.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/qmp-android-smoke"
rm -rf "$WORK"
mkdir -p "$WORK"

WORK_ROOT="$WORK" AEMU_CACHE="$WORK/cache" bash "$ROOT/scripts/display-proof.sh" android

FRAME="$(find "$WORK/android" -name 't180-*.ppm' | sort | tail -1)"
test -s "$FRAME"
cp "$FRAME" "$WORK/screen-final.ppm"
echo "QMP Android display OK: $(basename "$FRAME")"
