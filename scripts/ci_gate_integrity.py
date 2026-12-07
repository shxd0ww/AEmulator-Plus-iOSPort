#!/usr/bin/env python3
"""Final fail-closed CI gate: no skipped shard, no missing ROM, no green lie."""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--results", type=Path, required=True)
    parser.add_argument("--expected", type=int, required=True)
    parser.add_argument("--manifest-result", required=True)
    parser.add_argument("--boot-result", required=True)
    parser.add_argument("--gate-result", required=True)
    parser.add_argument("--mode", required=True)
    args = parser.parse_args()
    errors: list[str] = []
    for name, value in (
        ("manifest", args.manifest_result), ("boot", args.boot_result), ("gate", args.gate_result),
    ):
        if value != "success":
            errors.append(f"{name} job was {value}; skips/cancellations are failures")
    result_files = [
        path for path in args.results.rglob("*.json")
        if path.name not in ("gate.json", "summary.json", "shard-summary.json", "integrity.json")
    ]
    ids = set()
    for path in result_files:
        try:
            value = json.loads(path.read_text())
        except json.JSONDecodeError:
            errors.append(f"invalid result JSON: {path}")
            continue
        if value.get("id"):
            ids.add(value["id"])
        if value.get("status") not in ("passed", "unsupported"):
            errors.append(f"{value.get('id')}: {value.get('status')} ({value.get('cause')})")
    if len(ids) != args.expected:
        errors.append(f"booted {len(ids)} unique ROMs, expected {args.expected}")
    shards = [json.loads(path.read_text()) for path in args.results.rglob("shard-summary.json")]
    for shard in shards:
        if shard.get("failures", 0) != 0:
            errors.append(f"shard {shard.get('category')}/{shard.get('shard')} reported {shard['failures']} failures")
    payload = {"mode": args.mode, "expected": args.expected, "booted": len(ids),
               "errors": errors, "passed": not errors}
    (args.results / "integrity.json").write_text(json.dumps(payload, indent=2) + "\n")
    print(json.dumps(payload, indent=2))
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(main())
