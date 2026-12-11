#!/usr/bin/env python3
"""Pin sha256 and size for public ROM manifest entries.

The script downloads only entries whose source type is ``public``. It never
guesses a digest: a failed download leaves the entry unresolved and is listed
in the JSON report. Store and local entries are reported as operator input.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "ci/roms.manifest.json"


def fetch(url: str, timeout: int, digest: bool) -> dict:
    request = urllib.request.Request(url, method="GET" if digest else "HEAD",
                                     headers={"User-Agent": "aemulator-manifest-pinner/1"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            if not digest:
                return {"ok": True, "status": response.status,
                        "size": int(response.headers.get("Content-Length") or 0)}
            value = hashlib.sha256()
            size = 0
            while True:
                chunk = response.read(1024 * 1024)
                if not chunk:
                    break
                value.update(chunk)
                size += len(chunk)
            return {"ok": True, "status": response.status, "sha256": value.hexdigest(), "size": size}
    except urllib.error.HTTPError as error:
        return {"ok": False, "status": error.code, "error": f"HTTP {error.code}"}
    except Exception as error:  # network, DNS, TLS, timeout
        return {"ok": False, "status": None, "error": f"{type(error).__name__}: {error}"}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    parser.add_argument("--apply", action="store_true", help="download and write sha256/size")
    parser.add_argument("--dry-run", action="store_true", help="HEAD every public URL, do not write")
    parser.add_argument("--limit", type=int, default=0)
    parser.add_argument("--workers", type=int, default=16)
    parser.add_argument("--timeout", type=int, default=30)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    document = json.loads(args.manifest.read_text())
    entries = [item for item in document["roms"] if (item.get("source") or {}).get("type") == "public"]
    if args.limit:
        entries = entries[: args.limit]

    def work(entry: dict) -> dict:
        url = entry["source"]["url"]
        result = fetch(url, args.timeout, digest=args.apply)
        result["id"] = entry["id"]
        result["url"] = url
        return result

    results: list[dict] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.workers)) as pool:
        for result in pool.map(work, entries):
            results.append(result)

    pinned = 0
    failures = []
    for result in results:
        if not result["ok"]:
            failures.append(result)
            continue
        if args.apply:
            entry = next(item for item in document["roms"] if item["id"] == result["id"])
            entry["sha256"] = result["sha256"]
            entry["size"] = result["size"]
            pinned += 1
    if args.apply and not args.dry_run:
        args.manifest.write_text(json.dumps(document, indent=2) + "\n")

    by_category: dict[str, int] = {}
    for item in document["roms"]:
        if item.get("sha256"):
            continue
        source = item.get("source") or {}
        key = f"{source.get('type', 'unknown')}:{item.get('category', 'unknown')}"
        by_category[key] = by_category.get(key, 0) + 1
    report = {
        "checked": len(results),
        "pinned": pinned,
        "failures": failures,
        "unresolved_by_source_category": dict(sorted(by_category.items())),
    }
    text = json.dumps(report, indent=2)
    print(text)
    if args.report:
        args.report.write_text(text + "\n")
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
