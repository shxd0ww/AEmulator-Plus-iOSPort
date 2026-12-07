#!/usr/bin/env bash
# Resolve one ROM from ci/roms.manifest.json. Missing ROM, hash or credential
# is a hard failure, never a skip.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 "$ROOT/scripts/fetch_rom.py" "$@"
