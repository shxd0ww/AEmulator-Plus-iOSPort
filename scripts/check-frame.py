#!/usr/bin/env python3
"""Classify one frame and fail unless it contains guest-drawn pixels."""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from display_probe import _ocr, classify  # noqa: E402
from PIL import Image  # noqa: E402


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: check-frame.py <image>", file=sys.stderr)
        return 2
    image = Image.open(sys.argv[1]).convert("RGB")
    report = classify(image, _ocr(image))
    print(json.dumps(report, indent=2))
    return 0 if report["verdict"] == "valid" else 1


if __name__ == "__main__":
    sys.exit(main())
