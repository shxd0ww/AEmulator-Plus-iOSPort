#!/usr/bin/env bash
# Historical entry point for the recovery ZIP path. It now uses the same
# imported-ROM provenance and pixel classifier as the display proof workflow;
# the old non-black pixel test accepted QEMU's placeholder surface.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/recovery-smoke"
rm -rf "$WORK"
mkdir -p "$WORK"

WORK_ROOT="$WORK" AEMU_CACHE="$WORK/cache" bash "$ROOT/scripts/imported-display-proof.sh"

FRAME="$(find "$WORK/imported-arm32/probe" -name 't030-*.png' | sort | tail -1)"
test -s "$FRAME"
cp "$FRAME" "$WORK/screen.png"
echo "Recovery ZIP display OK: $(basename "$FRAME")"
