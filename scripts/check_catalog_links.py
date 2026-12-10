#!/usr/bin/env python3
"""Fails when a catalog entry has no link or points at the AEmulator Plus repository."""
import json
import pathlib
import sys

FILES = ["ios/AEmulatorPlus/Resources/catalog_aemulator.json",
         "ios/AEmulatorPlus/Resources/catalog_xda.json"]
REPO = "somerandomusernam2/aemulator-plus"


def main() -> int:
    bad = []
    total = 0
    for path in FILES:
        data = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
        for section in data["sections"]:
            roms = list(section["roms"])
            for sub in section["subsections"]:
                roms += sub["roms"]
            for rom in roms:
                total += 1
                url = (rom.get("url") or "").strip()
                if not url:
                    bad.append(f"{rom['id']}: empty link")
                elif not url.lower().startswith(("http://", "https://")):
                    bad.append(f"{rom['id']}: not an http link: {url}")
                elif REPO in url.lower():
                    bad.append(f"{rom['id']}: points at the repository")
    if bad:
        print("\n".join(bad))
        return 1
    print(f"catalog links: {total} entries, no empty or repository links")
    return 0


if __name__ == "__main__":
    sys.exit(main())
