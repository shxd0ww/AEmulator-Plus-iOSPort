#!/usr/bin/env python3
"""Populate verified sha256/size values in ci/roms.manifest.json.

The script never downloads firmware. Point it at the exact artifact that was
verified by an operator, or at a local ROM-store directory.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "ci/roms.manifest.json"


def digest(path: Path) -> tuple[str, int]:
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest(), path.stat().st_size


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    parser.add_argument("--id")
    parser.add_argument("--file", type=Path)
    parser.add_argument("--scan-root", type=Path,
                        help="update every entry whose source key or id matches a file below this directory")
    parser.add_argument("--expected-result")
    parser.add_argument("--tracking-note")
    args = parser.parse_args()
    document = json.loads(args.manifest.read_text())
    entries = document["roms"]
    updated = 0
    if args.scan_root:
        for entry in entries:
            source = entry.get("source", {})
            key = source.get("key") or entry["id"]
            candidates = [args.scan_root / key, args.scan_root / f"{key}.zst"]
            path = next((candidate for candidate in candidates if candidate.exists()), None)
            if path:
                entry["sha256"], entry["size"] = digest(path)
                updated += 1
    elif args.id:
        entry = next((item for item in entries if item["id"] == args.id), None)
        if entry is None:
            print(f"unknown id: {args.id}", file=sys.stderr)
            return 1
        if not args.file:
            print("--file is required with --id", file=sys.stderr)
            return 1
        entry["sha256"], entry["size"] = digest(args.file)
        updated = 1
    else:
        parser.error("use --id/--file or --scan-root")
    if args.expected_result:
        for entry in entries:
            if args.id is None or entry["id"] == args.id:
                entry["expected_result"] = args.expected_result
    if args.tracking_note:
        for entry in entries:
            if args.id is None or entry["id"] == args.id:
                entry["tracking_note"] = args.tracking_note
    args.manifest.write_text(json.dumps(document, indent=2) + "\n")
    print(f"updated {updated} manifest entries")
    return 0


if __name__ == "__main__":
    sys.exit(main())
