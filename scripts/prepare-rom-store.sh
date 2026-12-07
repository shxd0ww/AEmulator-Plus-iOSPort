#!/usr/bin/env bash
# Prepare boot-relevant ROM parts, zstd-compress them, upload to an S3-compatible
# bucket, and print manifest entries. Never uploads to a workflow artifact and
# never prints credentials.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_DIR="${1:?usage: prepare-rom-store.sh <local-rom-folder> [category] [prefix]}"
CATEGORY="${2:-other}"
PREFIX="${3:-roms}"
: "${ROM_STORE_ENDPOINT:?ROM_STORE_ENDPOINT is required}"
: "${ROM_STORE_BUCKET:?ROM_STORE_BUCKET is required}"
: "${ROM_STORE_KEY_ID:?ROM_STORE_KEY_ID is required}"
: "${ROM_STORE_SECRET:?ROM_STORE_SECRET is required}"
command -v aws >/dev/null || { echo "awscli is required" >&2; exit 1; }
command -v zstd >/dev/null || { echo "zstd is required" >&2; exit 1; }
command -v sha256sum >/dev/null || { echo "sha256sum is required" >&2; exit 1; }
command -v 7z >/dev/null || { echo "p7zip-full is required for .7z inputs" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
OUT="$WORK/entries.jsonl"
: > "$OUT"

for file in "$SOURCE_DIR"/*; do
    [ -f "$file" ] || continue
    base="$(basename "$file")"
    id="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-|-$//g')"
    stage="$WORK/$id"
    mkdir -p "$stage"
    case "$base" in
        *.zip)
            python3 - "$file" "$stage" <<'PY'
import sys, zipfile
from pathlib import Path
archive, out = Path(sys.argv[1]), Path(sys.argv[2])
with zipfile.ZipFile(archive) as z:
    wanted = [n for n in z.namelist() if Path(n).name.lower() in {
        "system.img", "system_a.img", "system_b.img", "vendor.img",
        "boot.img", "recovery.img", "super.img", "system.new.dat",
        "system.transfer.list",
    } or n.lower().startswith(("system/", "vendor/", "product/"))]
    if not wanted:
        wanted = [n for n in z.namelist() if not n.endswith("/")]
    for name in wanted:
        info = z.getinfo(name)
        target = out / name
        if name.endswith("/"):
            target.mkdir(parents=True, exist_ok=True)
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(z.read(info))
PY
            ;;
        *.7z)
            7z x -y -o"$stage" "$file"
            ;;
        *.xz|*.gz|*.lz4)
            name="$(basename "$file")"
            name="${name%.*}"
            case "$file" in
                *.xz) xz -d -c "$file" > "$stage/$name" ;;
                *.gz) gzip -d -c "$file" > "$stage/$name" ;;
                *.lz4) lz4 -d -c "$file" > "$stage/$name" ;;
            esac
            ;;
        *.tar|*.tar.md5)
            if ! tar -xf "$file" -C "$stage" --wildcards \
                'system.img' 'system_a.img' 'system_b.img' 'vendor.img' 'boot.img' 'recovery.img' 'super.img' 2>/dev/null; then
                tar -xf "$file" -C "$stage"
            fi
            if [ -z "$(find "$stage" -type f -print -quit)" ]; then
                tar -xf "$file" -C "$stage"
            fi
            ;;
        *)
            cp "$file" "$stage/"
            ;;
    esac
    if [ -z "$(find "$stage" -type f -print -quit)" ]; then
        echo "no boot-relevant files found in $base" >&2
        exit 1
    fi
    tar -C "$stage" -cf "$WORK/$id.tar" .
    zstd -19 -q -f "$WORK/$id.tar" -o "$WORK/$id.tar.zst"
    sha="$(sha256sum "$WORK/$id.tar.zst" | awk '{print $1}')"
    size="$(stat -c %s "$WORK/$id.tar.zst")"
    key="$PREFIX/$id.tar.zst"
    AWS_ACCESS_KEY_ID="$ROM_STORE_KEY_ID" AWS_SECRET_ACCESS_KEY="$ROM_STORE_SECRET" \
        aws s3 cp "$WORK/$id.tar.zst" "s3://$ROM_STORE_BUCKET/$key" \
        --endpoint-url "$ROM_STORE_ENDPOINT" --only-show-errors
    python3 - "$id" "$base" "$CATEGORY" "$key" "$sha" "$size" >> "$OUT" <<'PY'
import json, sys
id_, name, category, key, sha, size = sys.argv[1:]
print(json.dumps({
    "id": id_, "name": name, "category": category,
    "firmware_format": "recoveryZip",
    "source": {"type": "store", "key": key, "compression": "zstd"},
    "sha256": sha, "size": int(size),
    "expected_result": "boots-to-launcher",
    "tracking_note": "Prepared from the local store; CI must prove launcher frame and sys.boot_completed.",
    "timeout_seconds": 900, "smoke_priority": 0,
}))
PY
done
cat "$OUT"
