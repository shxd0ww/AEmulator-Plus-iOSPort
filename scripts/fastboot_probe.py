#!/usr/bin/env python3
"""Run one QEMU boot and record phase/frame timings, optionally savevm.

The command after ``--`` is the complete QEMU command. This script is used by
CI for the fast-profile benchmark and the snapshot save/resume job. It is a
measurement tool, not a claim that a guest reached Android's launcher.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from display_probe import QMP  # noqa: E402


def classify_ppm(path: Path) -> dict:
    """Small dependency-free P6 reader. Good enough for a non-black check."""
    raw = path.read_bytes()
    if not raw.startswith(b"P6"):
        raise ValueError("not a P6 PPM")
    fields: list[bytes] = []
    index = 2
    while len(fields) < 3:
        while index < len(raw) and raw[index:index + 1].isspace():
            index += 1
        if raw[index:index + 1] == b"#":
            index = raw.index(b"\n", index) + 1
            continue
        start = index
        while index < len(raw) and not raw[index:index + 1].isspace():
            index += 1
        fields.append(raw[start:index])
    width, height, maximum = (int(field) for field in fields)
    if maximum != 255:
        raise ValueError("only 8-bit PPM is supported")
    index += 1
    pixels = raw[index:index + width * height * 3]
    non_dark = 0
    colours: set[tuple[int, int, int]] = set()
    for offset in range(0, len(pixels), 3 * 8):
        red, green, blue = pixels[offset:offset + 3]
        if (red + green + blue) > 60:
            non_dark += 1
            if len(colours) < 512:
                colours.add((red, green, blue))
    if non_dark == 0:
        verdict, reason = "blank", "frame is dark"
    elif len(colours) <= 2:
        verdict, reason = "uniform", "frame is a flat colour"
    else:
        verdict, reason = "valid", "frame has guest pixels"
    return {"verdict": verdict, "reason": reason, "width": width, "height": height}

MARKERS = [
    ("kernel", ("aemu-init: stage=userspace", "Linux version")),
    ("kernel_console", ("aemu-init: stage=fb0-present", "fb0:")),
    ("init", ("aemu-init: stage=exec-userspace", "init: init first stage started")),
    ("services", ("init: starting service",)),
    ("zygote_preload", ("Preloading classes",)),
    ("boot_animation", ("bootanim",)),
    ("launcher", ("sys.boot_completed=1", "Boot completed")),
]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--work", required=True)
    parser.add_argument("--qmp-port", type=int, required=True)
    parser.add_argument("--serial", required=True)
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("--savevm", action="store_true")
    parser.add_argument("--savevm-after", default="launcher",
                        help="save once this phase is observed when no frame exists")
    parser.add_argument("--loadvm", action="store_true")
    parser.add_argument("--require-frame", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        parser.error("missing QEMU command after --")

    if not any(part.startswith("tcp:127.0.0.1:") for part in command):
        command += ["-qmp", f"tcp:127.0.0.1:{args.qmp_port},server=on,wait=off"]
    if "-serial" not in command:
        command += ["-serial", f"file:{args.serial}"]

    work = Path(args.work)
    work.mkdir(parents=True, exist_ok=True)
    serial = Path(args.serial)
    serial.unlink(missing_ok=True)
    started = time.monotonic()
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    qmp: QMP | None = None
    phases: dict[str, float] = {}
    first_frame: float | None = None
    boot_completed: float | None = None
    frames: list[dict] = []
    snapshot_saved = False
    error: str | None = None

    try:
        qmp = QMP("127.0.0.1", args.qmp_port, timeout=30)
        next_capture = 0.0
        frame_index = 0
        while time.monotonic() - started < args.timeout:
            elapsed = time.monotonic() - started
            text = serial.read_text(errors="replace") if serial.exists() else ""
            for phase, needles in MARKERS:
                if phase not in phases and any(n in text for n in needles):
                    phases[phase] = round(elapsed, 3)
            if "sys.boot_completed=1" in text or "Boot completed" in text:
                boot_completed = boot_completed or round(elapsed, 3)

            if elapsed >= next_capture:
                next_capture = elapsed + 1.0
                ppm = work / f"frame-{frame_index}.ppm"
                frame_index += 1
                ppm.unlink(missing_ok=True)
                response = None
                for head in (0, 1, 2):
                    response = qmp.command("screendump", {"filename": str(ppm), "device": "video0", "head": head})
                    if response.get("error") is None and ppm.exists():
                        break
                if response is None or response.get("error") is not None:
                    response = qmp.command("screendump", {"filename": str(ppm)})
                if response.get("error") is not None:
                    frames.append({"at": round(elapsed, 3), "error": response.get("error")})
                if response.get("error") is None and ppm.exists():
                    try:
                        report = classify_ppm(ppm)
                        entry = {
                            "at": round(elapsed, 3),
                            "verdict": report["verdict"],
                            "reason": report["reason"],
                            "width": report["width"],
                            "height": report["height"],
                        }
                        frames.append(entry)
                        if first_frame is None and report["verdict"] == "valid":
                            first_frame = round(elapsed, 3)
                            phases["first_frame"] = first_frame
                    finally:
                        ppm.unlink(missing_ok=True)

            save_ready = (args.savevm_after in phases
                          or (args.savevm_after == "first_frame" and first_frame is not None)
                          or (args.savevm_after == "boot_completed" and boot_completed is not None))
            if args.savevm and save_ready:
                result = qmp.command("human-monitor-command",
                                     {"command-line": "savevm aemu-booted"})
                snapshot_saved = "error" not in result and "return" in result
                break
            if args.loadvm and first_frame is not None:
                break
            if process.poll() is not None:
                break
            time.sleep(0.25)
    except Exception as exc:  # noqa: BLE001 - report CI-visible failure
        error = str(exc)
    finally:
        if qmp is not None:
            try:
                qmp.command("quit")
            except Exception:
                pass
            qmp.close()
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)

    report = {
        "command": command,
        "elapsed_seconds": round(time.monotonic() - started, 3),
        "phases": phases,
        "first_valid_frame_seconds": first_frame,
        "boot_completed_seconds": boot_completed,
        "frames": frames,
        "snapshot_saved": snapshot_saved,
        "loadvm": args.loadvm,
        "error": error,
        "stderr_tail": process.stderr.read().decode("utf-8", "replace")[-4000:] if process.stderr else "",
    }
    (work / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    if args.require_frame and first_frame is None:
        return 1
    if error:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
