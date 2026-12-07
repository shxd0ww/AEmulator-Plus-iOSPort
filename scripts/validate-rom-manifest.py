#!/usr/bin/env python3
"""Fail-closed validation for ci/roms.manifest.json and the ROM store policy."""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / "ios/AEmulatorApp/Resources/rom-catalog.json"
MANIFEST = ROOT / "ci/roms.manifest.json"
CATEGORIES = {
    "aosp", "samsung", "miui", "lineage", "xda", "motorola", "htc", "tv",
    "coloros", "harmony", "wear", "official-misc", "other",
}
FORMATS = {
    "androidX86ISO", "recoveryZip", "odinTar", "googleFactoryTgz", "systemImage",
    "otaNewDatBr", "motorolaSbf", "sparseImage", "edlImage", "spreadtrumPac",
    "htcNbh", "htcRuuexe", "rawNand", "unknown",
}
EXPECTED = re.compile(r"^(boots-to-launcher|unsupported:[a-z0-9-]+)$")
SHA256 = re.compile(r"^[0-9a-f]{64}$")
ALLOWED_TRACKED = (
    "ios/AEmulatorCore/Tests/AEmulatorCoreTests/Fixtures/",
    "third_party/seabios/",
)


def error(errors: list[str], message: str) -> None:
    errors.append(message)


def selected_ids(manifest: dict, mode: str) -> set[str]:
    if mode == "all":
        return {item["id"] for item in manifest["roms"]}
    by_category: dict[str, list[dict]] = {}
    for item in manifest["roms"]:
        by_category.setdefault(item["category"], []).append(item)
    chosen: set[str] = set()
    for items in by_category.values():
        candidates = [item for item in items if item.get("expected_result") == "boots-to-launcher"]
        normal = [item for item in candidates if item.get("smoke_priority", 0) < 100]
        pool = normal or candidates or items
        chosen.add(sorted(pool, key=lambda item: item["id"])[0]["id"])
    chosen.update(item["id"] for item in manifest["roms"] if item.get("smoke_priority", 0) >= 100)
    return chosen


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    parser.add_argument("--catalog", type=Path, default=CATALOG)
    parser.add_argument("--mode", choices=("smoke", "all"), default="all")
    parser.add_argument("--allow-unresolved", action="store_true",
                        help="development only: permit null sha256/size")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    errors: list[str] = []
    manifest = json.loads(args.manifest.read_text())
    catalog = json.loads(args.catalog.read_text())["roms"]
    roms = manifest.get("roms", [])
    by_id = {item.get("id"): item for item in roms}
    if len(by_id) != len(roms):
        error(errors, "duplicate manifest ids")
    if len(roms) != len(catalog) + 2:
        error(errors, f"manifest has {len(roms)} entries, expected {len(catalog) + 2}")
    catalog_ids = {str(item.get("id")) for item in catalog}
    present_catalog = {str(item.get("catalog_id")) for item in roms if item.get("catalog_id") is not None}
    if catalog_ids != present_catalog:
        error(errors, f"catalog coverage mismatch: missing={sorted(catalog_ids - present_catalog)[:5]} extra={sorted(present_catalog - catalog_ids)[:5]}")
    if {item.get("category") for item in roms} != CATEGORIES:
        error(errors, "manifest categories do not match the 13 canonical categories")
    required = {"legacy-novara-os-p500", "legacy-htc-desire-hd-cm7"}
    if not required.issubset(by_id):
        error(errors, "required Novara/CM7 entries are missing")

    scope = selected_ids(manifest, args.mode)
    for item in roms:
        ident = item.get("id", "<missing>")
        if not item.get("name"):
            error(errors, f"{ident}: missing name")
        if item.get("category") not in CATEGORIES:
            error(errors, f"{ident}: invalid category")
        if item.get("firmware_format") not in FORMATS:
            error(errors, f"{ident}: invalid firmware_format")
        expected = item.get("expected_result", "")
        if not EXPECTED.match(expected):
            error(errors, f"{ident}: invalid expected_result")
        if expected.startswith("unsupported:") and not item.get("tracking_note"):
            error(errors, f"{ident}: unsupported entry needs a tracking_note")
        source = item.get("source") or {}
        if source.get("type") not in {"public", "store", "local"}:
            error(errors, f"{ident}: invalid source type")
        if source.get("type") == "public":
            url = source.get("url", "")
            parsed = urlparse(url)
            if parsed.scheme not in ("http", "https") or not parsed.netloc or parsed.username or parsed.password:
                error(errors, f"{ident}: public source must be a direct HTTP(S) URL without credentials")
        elif source.get("type") == "store" and not source.get("key"):
            error(errors, f"{ident}: store source needs a key")
        elif source.get("type") == "local" and not source.get("path"):
            error(errors, f"{ident}: local source needs a path")
        if ident in scope and not args.allow_unresolved:
            if not SHA256.match(str(item.get("sha256") or "")):
                error(errors, f"{ident}: unresolved sha256 (required for {args.mode})")
            if not isinstance(item.get("size"), int) or item.get("size", 0) <= 0:
                error(errors, f"{ident}: unresolved size (required for {args.mode})")

    tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files"], capture_output=True, text=True, check=True).stdout.splitlines()
    forbidden = []
    for path in tracked:
        lower = path.lower()
        if any(lower.startswith(prefix.lower()) for prefix in ALLOWED_TRACKED):
            continue
        if lower.endswith((".zip", ".img", ".iso", ".tar", ".tgz", ".gz", ".xz", ".7z", ".sbf", ".pac", ".nbh", ".bin")):
            forbidden.append(path)
    if forbidden:
        error(errors, "tracked firmware-like files are forbidden: " + ", ".join(forbidden[:8]))

    result = {
        "schema": 1,
        "mode": args.mode,
        "entries": len(roms),
        "catalog_entries": len(catalog),
        "categories": sorted(CATEGORIES),
        "scope_entries": len(scope),
        "errors": errors,
        "valid": not errors,
    }
    print(json.dumps(result, indent=2) if args.json else ("ROM manifest valid" if not errors else "\n".join(errors)))
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(main())
