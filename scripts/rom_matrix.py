#!/usr/bin/env python3
"""Plan, execute, gate and report the real-ROM CI matrix.

A missing result is a failure. A skipped shard is a failure. An expected
launcher ROM that did not produce a captured UI frame is a failure.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import unquote, urlparse
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "ci/roms.manifest.json"
GRAPHICS_STAGES = [
    "baseline", "software-gralloc", "hwc-disabled", "fb-rgb565", "fb-rgba8888",
    "fb-bgra", "lower-resolution", "more-ram", "dalvik-jit-off",
    "armv6-compat", "alternate-kernel",
]
STAGE_NEXT = {stage: GRAPHICS_STAGES[index + 1] for index, stage in enumerate(GRAPHICS_STAGES[:-1])}


def load_manifest(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text())


def selected(manifest: dict[str, Any], mode: str, category: str | None = None) -> list[dict[str, Any]]:
    roms = manifest["roms"]
    if mode == "all":
        return [item for item in roms if category is None or item["category"] == category]
    by_category: dict[str, list[dict[str, Any]]] = {}
    for item in roms:
        by_category.setdefault(item["category"], []).append(item)
    chosen: dict[str, dict[str, Any]] = {}
    for name, items in by_category.items():
        candidates = [item for item in items if item["expected_result"] == "boots-to-launcher"]
        normal = [item for item in candidates if item.get("smoke_priority", 0) < 100]
        pool = normal or candidates or items
        chosen[name] = sorted(
            pool,
            key=lambda item: (not item.get("size"), item.get("size") or 0, item["id"]),
        )[0]
    for item in roms:
        if item.get("smoke_priority", 0) >= 100:
            chosen[item["id"]] = item
    result = list({item["id"]: item for item in chosen.values()}.values())
    if category:
        result = [item for item in result if item["category"] == category]
    return sorted(result, key=lambda item: item["id"])


def shard_of(item: dict[str, Any], shards: int) -> int:
    digest = hashlib.sha256(item["id"].encode()).hexdigest()
    return int(digest[:8], 16) % max(1, shards)


def plan(manifest: dict[str, Any], mode: str, shards: int) -> list[dict[str, Any]]:
    groups: list[dict[str, Any]] = []
    for category in sorted({item["category"] for item in manifest["roms"]}):
        items = selected(manifest, mode, category)
        if not items:
            continue
        count = 1 if mode == "smoke" else max(1, shards)
        for index in range(count):
            ids = [item["id"] for item in items if shard_of(item, count) == index]
            if ids:
                groups.append({"category": category, "shard": index, "shard_count": count,
                               "count": len(ids), "ids": ids})
    return groups


def prepare_assets(work: Path) -> Path:
    assets = work / "assets"
    assets.mkdir(parents=True, exist_ok=True)
    for name in ("init.rc", "ueventd.rc", "default.prop", "init.goldfish.rc"):
        shutil.copyfile(ROOT / "ios/AEmulatorApp/Resources/boot" / name, assets / name)
    shutil.copyfile(ROOT / "ios/QemuProbe/Resources/aemu-init", assets / "aemu-init")
    return assets


def write_result(results: Path, result: dict[str, Any]) -> None:
    results.mkdir(parents=True, exist_ok=True)
    (results / f"{result['id']}.json").write_text(json.dumps(result, indent=2) + "\n")


def run_one(item: dict[str, Any], args: argparse.Namespace, assets: Path, results: Path) -> dict[str, Any]:
    work = args.work_root / item["id"]
    work.mkdir(parents=True, exist_ok=True)
    rom = work / "source.rom"
    base: dict[str, Any] = {
        "schema": 1,
        "id": item["id"],
        "name": item["name"],
        "category": item["category"],
        "expected_result": item["expected_result"],
        "run_id": os.environ.get("GITHUB_RUN_ID", "local"),
        "engine": "system",
        "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "graphics_ladder": [],
        "engine_status": "full-system-qemu",
    }
    fetch = subprocess.run(
        [str(ROOT / "scripts/fetch-rom.sh"), "--id", item["id"],
         "--manifest", str(args.manifest), "--dest", str(rom), "--delete-after", "--json"],
        capture_output=True, text=True,
    )
    expected = item["expected_result"]
    if fetch.returncode != 0:
        if expected.startswith("unsupported:"):
            base.update(status="unsupported", stage="fetch", cause=expected,
                        detail=fetch.stderr.strip()[-2000:], frames=[], stages={})
        else:
            base.update(status="failed", stage="fetch", cause="rom-missing",
                        detail=fetch.stderr.strip()[-2000:], frames=[], stages={})
        write_result(results, base)
        return base

    final: dict[str, Any] | None = None
    stage = "baseline"
    while stage is not None:
        prepared_path = work / f"prepared-{stage}.json"
        prepared_dir = work / f"prepared-{stage}"
        shutil.rmtree(prepared_dir, ignore_errors=True)
        prepared_dir.mkdir(parents=True, exist_ok=True)
        kernel = args.kernel
        prepare = subprocess.run(
            [args.tool, str(rom), str(prepared_dir), str(kernel), str(assets), stage],
            capture_output=True, text=True,
        )
        if prepare.returncode == 0:
            probe = json.loads(prepare.stdout)
            if probe.get("architecture") in ("x86", "x86_64") and args.kernel_x86:
                shutil.rmtree(prepared_dir, ignore_errors=True)
                prepared_dir.mkdir(parents=True, exist_ok=True)
                kernel = args.kernel_x86
                prepare = subprocess.run(
                    [args.tool, str(rom), str(prepared_dir), str(kernel), str(assets), stage],
                    capture_output=True, text=True,
                )
        if prepare.returncode != 0:
            if expected.startswith("unsupported:"):
                final = {
                    **base, "status": "unsupported", "stage": "import", "cause": expected,
                    "detail": prepare.stderr.strip()[-3000:], "frames": [], "stages": {},
                }
                base["graphics_ladder"].append({"stage": stage, "result": "unsupported", "cause": expected})
            else:
                final = {
                    **base, "status": "failed", "stage": "import", "cause": "import-failed",
                    "detail": prepare.stderr.strip()[-3000:], "frames": [], "stages": {},
                }
                base["graphics_ladder"].append({"stage": stage, "result": "failed", "cause": "import-failed"})
            break
        prepared_path.write_text(prepare.stdout)
        proof_work = work / f"proof-{stage}"
        proof_work.mkdir(parents=True, exist_ok=True)
        proof = subprocess.run(
            [sys.executable, str(ROOT / "scripts/rom_boot_proof.py"),
             "--prepared", str(prepared_path), "--rom", str(rom), "--work", str(proof_work),
             "--timeout", str(item.get("timeout_seconds") or args.timeout),
             "--expected", item["expected_result"], "--graphics-stage", stage,
             "--run-id", base["run_id"]],
            capture_output=True, text=True,
        )
        result_path = proof_work / "result.json"
        if result_path.exists():
            final = json.loads(result_path.read_text())
            final["id"] = item["id"]
            final["name"] = item["name"]
            final["category"] = item["category"]
            final["expected_result"] = item["expected_result"]
            final["engine"] = base["engine"]
            final["engine_status"] = base["engine_status"]
            final["graphics_ladder"] = base["graphics_ladder"] + [{
                "stage": stage, "result": final.get("status"),
                "cause": final.get("cause"),
            }]
            final["log"] = str(proof_work / "serial.log")
            final["frames"] = final.get("frames", [])
            final["work"] = str(proof_work)
        else:
            final = {
                **base, "status": "failed", "stage": "proof", "cause": "proof-crashed",
                "detail": (proof.stderr or proof.stdout)[-3000:], "frames": [], "stages": {},
                "graphics_ladder": base["graphics_ladder"],
            }
            base["graphics_ladder"].append({"stage": stage, "result": "failed", "cause": "proof-crashed"})
            break
        if final.get("status") in ("passed", "unexpected-pass"):
            break
        if item["expected_result"].startswith("unsupported:") and final.get("status") == "unsupported":
            break
        next_stage = STAGE_NEXT.get(stage)
        if next_stage is None:
            break
        base["graphics_ladder"].append({
            "stage": stage, "result": final.get("status"), "cause": final.get("cause"),
        })
        stage = next_stage

    assert final is not None
    proof_work = Path(final.get("work", "")) if final.get("work") else None
    if proof_work and proof_work.exists():
        artifact_dir = results / item["id"]
        artifact_dir.mkdir(parents=True, exist_ok=True)
        frames_src = proof_work / "frames"
        if frames_src.exists():
            target_frames = artifact_dir / "frames"
            target_frames.mkdir(parents=True, exist_ok=True)
            for png in frames_src.glob("*.png"):
                shutil.copyfile(png, target_frames / png.name)
        for name in ("serial.log", "qemu.stderr", "result.json"):
            if (proof_work / name).exists():
                shutil.copyfile(proof_work / name, artifact_dir / name)
        copied = []
        for frame in final.get("frames", []):
            original = Path(frame.get("png", ""))
            target = artifact_dir / "frames" / original.name
            frame = dict(frame)
            frame["png"] = str(target.relative_to(results))
            frame["path"] = frame["png"]
            copied.append(frame)
        final["frames"] = copied
        final["log"] = str((artifact_dir / "serial.log").relative_to(results))
    write_result(results, final)
    for path in work.glob("prepared-*"):
        if path.is_dir():
            shutil.rmtree(path, ignore_errors=True)
        else:
            path.unlink(missing_ok=True)
    rom.unlink(missing_ok=True)
    return final


def command_plan(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest)
    groups = plan(manifest, args.mode, args.shards)
    payload = {
        "mode": args.mode,
        "shards": args.shards,
        "include": groups,
        "expected_count": sum(group["count"] for group in groups),
    }
    print(json.dumps(payload, indent=2))
    return 0


def command_run(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest)
    items = selected(manifest, args.mode, args.category)
    if args.mode != "smoke":
        items = [item for item in items if shard_of(item, args.shard_count) == args.shard_index]
    assets = prepare_assets(args.work_root)
    failures = 0
    for item in items:
        result = run_one(item, args, assets, args.results)
        print(f"{item['id']}: {result.get('status')} stage={result.get('stage')} cause={result.get('cause')}", flush=True)
        if result.get("status") not in ("passed", "unsupported"):
            failures += 1
    summary = {"mode": args.mode, "category": args.category, "shard": args.shard_index,
               "selected": len(items), "failures": failures}
    (args.results / "shard-summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    return 1 if failures else 0


def result_files(results: Path) -> list[Path]:
    ignored = ("shard-summary.json", "summary.json", "gate.json", "integrity.json")
    return sorted(path for path in results.rglob("*.json") if path.name not in ignored)


def command_gate(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest)
    expected = selected(manifest, args.mode)
    by_id = {item["id"]: item for item in expected}
    results: dict[str, dict[str, Any]] = {}
    for path in result_files(args.results):
        try:
            value = json.loads(path.read_text())
        except json.JSONDecodeError:
            continue
        if value.get("id") in by_id:
            results[value["id"]] = value
    errors: list[str] = []
    if len(results) != len(by_id):
        errors.append(f"booted {len(results)} ROMs, manifest requires {len(by_id)}")
    for ident, item in by_id.items():
        result = results.get(ident)
        if result is None:
            errors.append(f"{ident}: no result (missing shard or skipped boot)")
            continue
        status = result.get("status")
        expected_result = item["expected_result"]
        if expected_result == "boots-to-launcher":
            if status != "passed":
                errors.append(f"{ident}: expected launcher, got {status} ({result.get('cause')})")
        elif expected_result.startswith("unsupported:"):
            if status == "passed":
                errors.append(f"{ident}: marked unsupported but booted; update the manifest")
            elif status != "unsupported":
                errors.append(f"{ident}: unsupported ROM was not classified as unsupported ({status})")
        if result.get("expected_result") != expected_result:
            errors.append(f"{ident}: result expected_result does not match manifest")
    payload = {"mode": args.mode, "expected": len(by_id), "results": len(results),
               "errors": errors, "passed": not errors}
    (args.results / "gate.json").write_text(json.dumps(payload, indent=2) + "\n")
    print(json.dumps(payload, indent=2))
    return 0 if not errors else 1


def command_report(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest)
    expected = {item["id"]: item for item in selected(manifest, args.mode)}
    rows_by_id: dict[str, dict[str, Any]] = {}
    for path in result_files(args.results):
        try:
            result = json.loads(path.read_text())
        except json.JSONDecodeError:
            continue
        if result.get("id") in expected:
            rows_by_id[result["id"]] = result
    rows = list(rows_by_id.values())
    rows.sort(key=lambda item: (item.get("category", ""), item.get("id", "")))
    run_url = f"https://github.com/{os.environ.get('GITHUB_REPOSITORY', 'shxd0ww/AEmulator-Plus-iOSPort')}/actions/runs/{os.environ.get('GITHUB_RUN_ID', 'local')}"
    lines = [
        "# Real-ROM matrix results",
        "",
        "_This report was generated by an AI agent (OpenHands) on behalf of the repository owner._",
        "",
        f"Run: [{run_url}]({run_url}) · mode: `{args.mode}` · ROMs: {len(rows)}/{len(expected)}",
        "",
        "A row is PASS only with `sys.boot_completed=1` or a launcher activity, plus a classified real UI frame.",
        "",
        "| Category | ROM | Expected | Stage | Cause | Frame |",
        "|---|---|---|---|---|---|",
    ]
    for result in rows:
        frame = ""
        for value in result.get("frames", []):
            if value.get("verdict") == "valid":
                frame = Path(value.get("png", "")).name
                break
        lines.append(
            f"| {result.get('category','')} | {result.get('name', result.get('id'))} | "
            f"{result.get('expected_result','')} | {result.get('stage','')} | "
            f"{result.get('cause') or '—'} | {frame or '—'} |"
        )
    lines += ["", "## Per-category summary", "", "| Category | Total | Passed | Unsupported | Failed |", "|---|---:|---:|---:|---:|"]
    categories = sorted({item["category"] for item in expected.values()})
    for category in categories:
        subset = [item for item in rows if item.get("category") == category]
        passed = sum(1 for item in subset if item.get("status") == "passed")
        unsupported = sum(1 for item in subset if item.get("status") == "unsupported")
        failed = sum(1 for item in subset if item.get("status") not in ("passed", "unsupported"))
        total = len([x for x in expected.values() if x["category"] == category])
        lines.append(f"| {category} | {total} | {passed} | {unsupported} | {failed} |")
    report = "\n".join(lines) + "\n"
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(report)
    if args.pr_comment:
        args.pr_comment.parent.mkdir(parents=True, exist_ok=True)
        args.pr_comment.write_text(report)
    print(report)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    sub = parser.add_subparsers(dest="command", required=True)
    p_plan = sub.add_parser("plan")
    p_plan.add_argument("--mode", choices=("smoke", "all"), required=True)
    p_plan.add_argument("--shards", type=int, default=4)
    p_plan.set_defaults(func=command_plan)
    p_run = sub.add_parser("run")
    p_run.add_argument("--mode", choices=("smoke", "all"), required=True)
    p_run.add_argument("--category", required=True)
    p_run.add_argument("--shard-index", type=int, default=0)
    p_run.add_argument("--shard-count", type=int, default=1)
    p_run.add_argument("--results", type=Path, required=True)
    p_run.add_argument("--work-root", type=Path, required=True)
    p_run.add_argument("--kernel", type=Path, required=True)
    p_run.add_argument("--kernel-x86", type=Path, default=ROOT / "ios/QemuProbe/Resources/vmlinuz")
    p_run.add_argument("--tool", default=str(ROOT / "ios/AEmulatorCore/.build/debug/GenericBootTool"))
    p_run.add_argument("--timeout", type=float, default=900)
    p_run.set_defaults(func=command_run)
    p_gate = sub.add_parser("gate")
    p_gate.add_argument("--mode", choices=("smoke", "all"), required=True)
    p_gate.add_argument("--results", type=Path, required=True)
    p_gate.set_defaults(func=command_gate)
    p_report = sub.add_parser("report")
    p_report.add_argument("--mode", choices=("smoke", "all"), required=True)
    p_report.add_argument("--results", type=Path, required=True)
    p_report.add_argument("--output", type=Path)
    p_report.add_argument("--pr-comment", type=Path)
    p_report.set_defaults(func=command_report)
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
