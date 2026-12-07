#!/usr/bin/env python3
"""Read the guest framebuffer slots written by aemu-init.

The guest writes a 60-byte little-endian header plus the visible framebuffer
into a raw virtio-blk evidence disk. This module turns each valid slot into a
PNG so the proof can compare the guest's own scanout with the QEMU/VNC frame.
"""
from __future__ import annotations

import argparse
import json
import struct
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

MAGIC = b"AEMUFB1"
HEADER = struct.Struct("<8s13I")
HEADER_SIZE = 4096
SLOT_SIZE = 4 * 1024 * 1024
SLOTS = 8


def _raw_mode(header: dict[str, Any]) -> str | None:
    bpp = int(header["bpp"])
    red, green, blue = (int(header["red_offset"]), int(header["green_offset"]), int(header["blue_offset"]))
    if bpp == 32:
        if (red, green, blue) == (16, 8, 0):
            return "BGRA"
        if (red, green, blue) == (0, 8, 16):
            return "RGBA"
    elif bpp == 24:
        if (red, green, blue) == (16, 8, 0):
            return "BGR"
        if (red, green, blue) == (0, 8, 16):
            return "RGB"
    elif bpp == 16:
        if (red, green, blue) == (11, 5, 0):
            return "BGR;16"
    return None


def _write_png(raw: bytes, header: dict[str, Any], destination: Path) -> str | None:
    try:
        from PIL import Image
    except ImportError:
        return "Pillow is not installed"
    mode = _raw_mode(header)
    if mode is None:
        return f"unsupported pixel layout bpp={header['bpp']} rgb=({header['red_offset']},{header['green_offset']},{header['blue_offset']})"
    width, height, stride = int(header["width"]), int(header["height"]), int(header["stride"])
    try:
        target = "RGBA" if int(header["bpp"]) == 32 else "RGB"
        image = Image.frombytes(target, (width, height), raw, "raw", mode, stride, 1)
        image.convert("RGB").save(destination)
    except Exception as exc:  # noqa: BLE001 - report the concrete conversion error
        return f"{type(exc).__name__}: {exc}"
    return None


def read_evidence(path: Path, output_dir: Path | None = None) -> dict[str, Any]:
    result: dict[str, Any] = {"path": str(path), "slots": [], "valid_slots": 0}
    if not path.exists():
        result["error"] = "evidence disk does not exist"
        return result
    size = path.stat().st_size
    if output_dir is not None:
        output_dir.mkdir(parents=True, exist_ok=True)
    with path.open("rb") as handle:
        for slot in range(SLOTS):
            base = slot * SLOT_SIZE
            if base + HEADER_SIZE > size:
                break
            handle.seek(base)
            header_bytes = handle.read(HEADER_SIZE)
            if len(header_bytes) < HEADER.size:
                continue
            fields = HEADER.unpack_from(header_bytes)
            if fields[0].rstrip(b"\x00") != MAGIC:
                continue
            header = {
                "version": fields[1], "width": fields[2], "height": fields[3],
                "stride": fields[4], "bpp": fields[5], "bytes": fields[6],
                "red_offset": fields[7], "green_offset": fields[8],
                "blue_offset": fields[9], "transp_offset": fields[10],
                "timestamp": fields[11], "slot": fields[12], "flags": fields[13],
            }
            data_offset = base + HEADER_SIZE
            handle.seek(data_offset)
            raw = handle.read(int(header["bytes"]))
            entry: dict[str, Any] = dict(header, data_offset=data_offset, raw_bytes=len(raw))
            if len(raw) == int(header["bytes"]) and output_dir is not None:
                png = output_dir / f"guest-fb-slot{slot}.png"
                error = _write_png(raw, header, png)
                if error is None:
                    entry["png"] = str(png)
                else:
                    entry["png_error"] = error
                raw_path = output_dir / f"guest-fb-slot{slot}.raw"
                raw_path.write_bytes(raw)
                entry["raw"] = str(raw_path)
            result["slots"].append(entry)
            result["valid_slots"] += 1
    if not result["slots"]:
        result["error"] = "no AEMUFB1 slot found; guest did not dump fb0"
    return result


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--out", type=Path, default=None)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    result = read_evidence(args.evidence, args.out)
    print(json.dumps(result, indent=2) if args.json else json.dumps(result))
    return 0 if result["valid_slots"] else 1


if __name__ == "__main__":
    sys.exit(main())
