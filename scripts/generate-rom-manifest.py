#!/usr/bin/env python3
"""Generate ci/roms.manifest.json from the bundled ROM catalog.

Only metadata is written: names, public URLs or private-store keys, sizes and
hashes. Firmware bytes never enter the repository. Unknown artifact hashes are
kept as null on purpose; fetch-rom.sh and the manifest validator fail closed
until an operator populates them with scripts/update-rom-manifest.py.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path
from urllib.parse import unquote, urlparse

ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / "ios/AEmulatorApp/Resources/rom-catalog.json"
OUT = ROOT / "ci/roms.manifest.json"

# The catalog's 14 variant labels collapse to 13 canonical CI categories.
# Desktop (AluminumOS) is a single official firmware family and is grouped
# with the other official/miscellaneous variants.
CATEGORY_BY_VARIANT = {
    "AOSP, Nexus, Pixel UI, AOSP-like": "aosp",
    "Samsung": "samsung",
    "MIUI and HyperOS": "miui",
    "LineageOS, CyanogenMod, CrDroid, Evolution X, Infinity X": "lineage",
    "XDA index (known booting)": "xda",
    "Motorola": "motorola",
    "HTC": "htc",
    "TV": "tv",
    "ColorOS": "coloros",
    "HarmonyOS, EMUI": "harmony",
    "Wear": "wear",
    "Miscellaneous official variants (IoT, VR, Jamboard)": "official-misc",
    "Other": "other",
    "Desktop (AluminumOS)": "official-misc",
}

UNSUPPORTED_NAME = re.compile(
    r"\b(sdk|adt|eclipse|android studio|platform[- ]tools|fastboot|usb driver|"
    r"source code|source drop|documentation|emulator binary|avd|system image)\b",
    re.IGNORECASE,
)

FORMAT_BY_SUFFIX = (
    (".tar.md5", "odinTar"),
    (".system.new.dat.br", "otaNewDatBr"),
    (".iso", "androidX86ISO"),
    (".tgz", "googleFactoryTgz"),
    (".tar.gz", "googleFactoryTgz"),
    (".sbf", "motorolaSbf"),
    (".pac", "spreadtrumPac"),
    (".nbh", "htcNbh"),
    (".exe", "htcRuuexe"),
    (".simg", "sparseImage"),
    (".zip", "recoveryZip"),
    (".tar", "odinTar"),
    (".img", "systemImage"),
    (".bin", "edlImage"),
)

COMPRESSION_SUFFIXES = (".zst", ".zstd", ".xz", ".7z", ".gz", ".lz4")


def file_name(url: str) -> str:
    path = unquote(urlparse(url).path)
    return path.rsplit("/", 1)[-1] if path else ""


def detect_format(url: str, name: str) -> str:
    candidate = file_name(url) or name
    lower = candidate.lower()
    for suffix, value in FORMAT_BY_SUFFIX:
        if lower.endswith(suffix):
            return value
    for suffix in COMPRESSION_SUFFIXES:
        if lower.endswith(suffix):
            lower = lower[:-len(suffix)]
            break
    for suffix, value in FORMAT_BY_SUFFIX:
        if lower.endswith(suffix):
            return value
    return "unknown"


def compression_for(url: str) -> str | None:
    lower = file_name(url).lower()
    for suffix in (".zst", ".zstd", ".xz", ".7z", ".gz", ".lz4"):
        if lower.endswith(suffix):
            return suffix.lstrip(".")
    return None


def classify(entry: dict, fmt: str, url: str) -> tuple[str, str]:
    name = entry.get("name") or ""
    if fmt == "unknown":
        compression = compression_for(url)
        if compression:
            return "boots-to-launcher", (
                f"Source is a .{compression} wrapper; fetch-rom.sh decompresses it and the "
                "generic importer detects the inner container. CI must prove the launcher."
            )
        return "boots-to-launcher", "Container has no suffix-level detector; the importer must inspect it and CI must prove the launcher."
    if UNSUPPORTED_NAME.search(name):
        return "unsupported:not-a-device-image", "Catalog artifact is an SDK/tool/documentation bundle, not a device firmware image."
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        return "unsupported:source-not-direct", "Catalog source is not a direct HTTP(S) file URL."
    if parsed.netloc.lower() in {"xdaforums.com", "www.xdaforums.com"}:
        return "unsupported:source-is-web-page", "Catalog source is a forum page, not a firmware file."
    return "boots-to-launcher", ""


def stable_id(entry: dict, category: str) -> str:
    raw = f"{entry.get('id')}:{category}:{entry.get('name','')}"
    digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:12]
    slug = re.sub(r"[^a-z0-9]+", "-", (entry.get("name") or "rom").lower()).strip("-")[:48]
    return f"{category}-{entry.get('id')}-{slug or digest}"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--catalog", type=Path, default=CATALOG)
    parser.add_argument("--output", type=Path, default=OUT)
    args = parser.parse_args()
    document = json.loads(args.catalog.read_text())
    entries = document["roms"]
    result = []
    for entry in entries:
        variant = entry.get("variant") or ""
        category = CATEGORY_BY_VARIANT.get(variant)
        if category is None:
            raise SystemExit(f"unmapped catalog variant: {variant!r}")
        url = entry.get("download_url") or ""
        fmt = detect_format(url, entry.get("name") or "")
        expected, note = classify(entry, fmt, url)
        result.append({
            "id": stable_id(entry, category),
            "catalog_id": entry.get("id"),
            "name": entry.get("name") or "",
            "category": category,
            "variant": variant,
            "version_category": entry.get("version_category"),
            "device": entry.get("device"),
            "firmware_format": fmt,
            "source": {
                "type": "public",
                "url": url,
                **({"compression": compression_for(url)} if compression_for(url) else {}),
            },
            "sha256": None,
            "size": entry.get("file_size_bytes"),
            "expected_result": expected,
            "tracking_note": note or "Public catalog entry; CI must prove launcher frame and sys.boot_completed.",
            "timeout_seconds": 900,
            "smoke_priority": 1 if expected == "boots-to-launcher" else 0,
        })

    for extra in (
        {
            "id": "legacy-novara-os-p500", "catalog_id": None,
            "name": "Novara_OS_p500", "category": "xda",
            "variant": "XDA index (known booting)", "version_category": "2.x-3.x",
            "device": "LG Optimus One P500", "firmware_format": "recoveryZip",
            "source": {"type": "store", "key": "novara-os-p500.zip", "compression": "zstd"},
            "sha256": None, "size": None, "expected_result": "boots-to-launcher",
            "tracking_note": "Required ARMv7 CWM regression ROM; upload to the private store and set sha256/size.",
            "timeout_seconds": 900, "smoke_priority": 100,
        },
        {
            "id": "legacy-htc-desire-hd-cm7", "catalog_id": None,
            "name": "HTC Desire HD CM7", "category": "htc",
            "variant": "HTC", "version_category": "2.x-3.x",
            "device": "HTC Desire HD (ace)", "firmware_format": "recoveryZip",
            "source": {"type": "store", "key": "htc-desire-hd-cm7.zip", "compression": "zstd"},
            "sha256": None, "size": None, "expected_result": "boots-to-launcher",
            "tracking_note": "Required ARMv7 CWM regression ROM; upload to the private store and set sha256/size.",
            "timeout_seconds": 900, "smoke_priority": 100,
        },
    ):
        result.append(extra)

    result.sort(key=lambda item: (item["category"], item["id"]))
    payload = {
        "schema": 2,
        "generated_from": "ios/AEmulatorApp/Resources/rom-catalog.json",
        "catalog_entry_count": len(entries),
        "entry_count": len(result),
        "categories": sorted({item["category"] for item in result}),
        "notes": [
            "Firmware bytes are never stored in this repository or uploaded as artifacts.",
            "sha256=null means unresolved: fetch-rom.sh and manifest validation fail closed until populated.",
            "expected_result is either boots-to-launcher or unsupported:<reason-code>.",
        ],
        "roms": result,
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(payload, indent=2, sort_keys=False) + "\n")
    print(f"wrote {len(result)} entries to {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
