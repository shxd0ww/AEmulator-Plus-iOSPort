#!/usr/bin/env python3
"""Classify one frame and fail unless it contains guest-drawn pixels."""
import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from display_probe import _ocr, classify, frame_acceptable  # noqa: E402
from PIL import Image  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("image")
    parser.add_argument(
        "--allow-console",
        action="store_true",
        help="accept a real kernel console frame (VNC transport smoke only)",
    )
    args = parser.parse_args()
    image = Image.open(args.image).convert("RGB")
    report = classify(image, _ocr(image))
    print(json.dumps(report, indent=2))
    return 0 if frame_acceptable(report["verdict"], args.allow_console) else 1


if __name__ == "__main__":
    sys.exit(main())
