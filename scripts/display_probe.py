#!/usr/bin/env python3
"""QMP display probe with pixel-level placeholder detection.

QEMU exposes several non-guest surfaces. A non-black pixel count is not proof
of guest output: the "Guest has not initialized the display (yet)." surface
has more than 1000 non-black pixels and passes the old smoke threshold. This
probe classifies the actual pixels and keeps every frame it saw.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from dataclasses import dataclass, asdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

try:
    from PIL import Image
except ImportError:  # pragma: no cover - CI installs pillow
    Image = None  # type: ignore[assignment]

PLACEHOLDER_PHRASES = (
    "display output is not active",
    "guest has not initialized the display",
    "no graphic display device",
    "no display device",
)
GRAPHIC_TYPES = ("vga", "virtio-gpu", "virtio-vga", "ramfb", "bochs", "cirrus", "qxl")


@dataclass
class FrameReport:
    path: str
    png: str
    device: str | None
    head: int | None
    at: float
    width: int
    height: int
    verdict: str
    non_dark_pixels: int
    unique_colors: int
    variance: float
    text_rows: int
    text_bounds: list[int]
    ocr: str
    reason: str


class QMPError(RuntimeError):
    pass


class QMP:
    def __init__(self, host: str, port: int, timeout: float = 30.0) -> None:
        deadline = time.time() + timeout
        self.sock: socket.socket | None = None
        while time.time() < deadline:
            try:
                self.sock = socket.create_connection((host, port), timeout=2)
                break
            except OSError:
                time.sleep(0.25)
        if self.sock is None:
            raise QMPError(f"QMP did not listen on {host}:{port}")
        self.sock.settimeout(10)
        self.buffer = b""
        greeting = self._read_line()
        if b'"QMP"' not in greeting:
            raise QMPError(f"not a QMP greeting: {greeting[:200]!r}")
        self.command("qmp_capabilities")

    def _read_line(self) -> bytes:
        while b"\n" not in self.buffer:
            chunk = self.sock.recv(65536)  # type: ignore[union-attr]
            if not chunk:
                raise QMPError("QMP connection closed")
            self.buffer += chunk
        line, _, self.buffer = self.buffer.partition(b"\n")
        return line

    def command(self, name: str, arguments: dict[str, Any] | None = None) -> dict[str, Any]:
        payload: dict[str, Any] = {"execute": name}
        if arguments is not None:
            payload["arguments"] = arguments
        self.sock.sendall(json.dumps(payload).encode() + b"\n")  # type: ignore[union-attr]
        while True:
            message = json.loads(self._read_line())
            if "return" in message or "error" in message:
                return message

    def hmp(self, command: str) -> str:
        response = self.command("human-monitor-command", {"command-line": command})
        return str(response.get("return", ""))

    def close(self) -> None:
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None


def _read_ppm(path: Path) -> Image.Image:
    if Image is None:
        raise RuntimeError("Pillow is required to read QEMU PPM frames")
    image = Image.open(path)
    return image.convert("RGB")


def _ocr(image: Image.Image) -> str:
    tesseract = shutil.which("tesseract")
    if not tesseract:
        return ""
    try:
        temp = Path(os.environ.get("TMPDIR", "/tmp")) / f"aemu-ocr-{os.getpid()}.png"
        image.save(temp)
        result = subprocess.run([tesseract, str(temp), "stdout"], capture_output=True,
                                timeout=20, check=False)
        temp.unlink(missing_ok=True)
        return result.stdout.decode("utf-8", "replace").strip()
    except Exception:
        return ""


def classify(image: Image.Image, ocr_text: str = "") -> dict[str, Any]:
    width, height = image.size
    pixels = image.load()
    colours: set[tuple[int, int, int]] = set()
    non_dark = 0
    total_luma = 0.0
    total_luma_sq = 0.0
    row_has_text = [False] * height
    min_x, min_y, max_x, max_y = width, height, -1, -1

    for y in range(height):
        for x in range(width):
            red, green, blue = pixels[x, y]
            luma = (0.2126 * red + 0.7152 * green + 0.0722 * blue) / 255.0
            total_luma += luma
            total_luma_sq += luma * luma
            if len(colours) < 4096:
                colours.add((red, green, blue))
            if luma > 0.08:
                non_dark += 1
                row_has_text[y] = True
                min_x, min_y = min(min_x, x), min(min_y, y)
                max_x, max_y = max(max_x, x), max(max_y, y)

    count = width * height
    mean = total_luma / count
    variance = max(0.0, total_luma_sq / count - mean * mean)
    text_rows = sum(row_has_text)
    bounds = [min_x, min_y, max_x, max_y] if max_x >= min_x and max_y >= min_y else []
    text_height = bounds[3] - bounds[1] + 1 if bounds else height
    text_width = bounds[2] - bounds[0] + 1 if bounds else width
    centre_x = (bounds[0] + bounds[2]) / 2 if bounds else width / 2
    centre_y = (bounds[1] + bounds[3]) / 2 if bounds else height / 2
    lower_ocr = ocr_text.lower()
    ocr_placeholder = any(phrase in lower_ocr for phrase in PLACEHOLDER_PHRASES)
    kernel_markers = (
        "unhandled page fault", "kernel panic", "pc is at", "lr is at",
        "aemu: alive", "init: starting service", "binder:", "zygote",
        "surfaceflinger", "servicemanager", "freeing unused kernel memory",
        "run /init as init process", "random: crng init done",
    )
    ocr_kernel = any(marker in lower_ocr for marker in kernel_markers)

    if non_dark == 0:
        verdict, reason = "blank", "frame is uniformly dark"
    elif len(colours) <= 2 and variance < 0.0005:
        verdict, reason = "uniform", "frame is a single flat colour"
    elif ocr_placeholder:
        verdict, reason = "placeholder", f"OCR matched QEMU placeholder text: {ocr_text[:160]!r}"
    elif ocr_kernel and (len(colours) <= 16 or text_rows > height // 2):
        verdict, reason = "kernelConsole", f"OCR matched kernel/init text: {ocr_text[:160]!r}"
    elif non_dark < count * 0.35 and len(colours) <= 8 and text_rows > height // 2:
        verdict, reason = "kernelConsole", "sparse full-height low-colour text matches the kernel console"
    elif (
        len(colours) <= 4
        and non_dark > 20
        and 4 <= text_rows <= 24
        and text_height <= max(24, height // 8)
        and width // 5 <= text_width <= width * 4 // 5
        and abs(centre_x - width / 2) <= width / 10
        and abs(centre_y - height / 2) <= height / 10
    ):
        verdict, reason = "placeholder", "single centred low-colour text line matches QEMU no-scanout placeholder"
    elif len(colours) < 3 or variance < 0.001:
        verdict, reason = "low-information", "frame has too few colours or too little variance for an Android UI"
    else:
        verdict, reason = "valid", "frame contains guest-drawn pixels"

    return {
        "verdict": verdict,
        "width": width,
        "height": height,
        "non_dark_pixels": non_dark,
        "unique_colors": len(colours),
        "variance": round(variance, 6),
        "text_rows": text_rows,
        "text_bounds": bounds,
        "ocr": ocr_text[:500],
        "reason": reason,
    }


def frame_acceptable(verdict: str, allow_console: bool = False) -> bool:
    """Strict Android proof accepts only a real UI frame.

    The VNC transport smoke boots Alpine, whose only output is a kernel
    console. It may accept kernelConsole because it is proving the RFB/VNC
    capture path, not Android UI. Placeholder, blank, uniform and
    low-information frames are never accepted.
    """
    return verdict == "valid" or (allow_console and verdict == "kernelConsole")


def graphic_devices(qmp: QMP) -> list[str]:
    tree = qmp.hmp("info qtree")
    devices: list[str] = []
    for line in tree.splitlines():
        match = re.match(r'\s*dev: ([^,]+), id "([^"]+)"', line)
        if not match:
            continue
        device_type, device_id = match.group(1).lower(), match.group(2)
        if any(token in device_type for token in GRAPHIC_TYPES) and device_id not in devices:
            devices.append(device_id)
    return devices


def capture(qmp: QMP, out_dir: Path, label: str, devices: list[str | None],
            heads: list[int | None], at: float) -> list[FrameReport]:
    reports: list[FrameReport] = []
    for device in devices:
        for head in heads:
            suffix = f"{label}-{device or 'default'}-head{head if head is not None else 'default'}"
            ppm = out_dir / f"{suffix}.ppm"
            png = out_dir / f"{suffix}.png"
            args: dict[str, Any] = {"filename": str(ppm)}
            if device:
                args["device"] = device
            if head is not None:
                args["head"] = head
            response = qmp.command("screendump", args)
            if "error" in response:
                if head is not None:
                    response = qmp.command("screendump", {"filename": str(ppm), **({"device": device} if device else {})})
                if "error" in response:
                    continue
            if not ppm.exists() or ppm.stat().st_size == 0:
                continue
            try:
                image = _read_ppm(ppm)
            except Exception:
                continue
            ocr_text = _ocr(image)
            image.save(png)
            result = classify(image, ocr_text)
            reports.append(FrameReport(path=str(ppm), png=str(png), device=device, head=head,
                                       at=at, **result))
    return reports


def wait_for_time(start: float, seconds: float, process: subprocess.Popen[bytes]) -> bool:
    while True:
        remaining = start + seconds - time.time()
        if remaining <= 0:
            return process.poll() is None
        if process.poll() is not None:
            return False
        time.sleep(min(0.25, remaining))


def run_once(args: argparse.Namespace, index: int, out_root: Path) -> dict[str, Any]:
    run_dir = out_root / f"run-{index:02d}"
    frames_dir = run_dir / "frames"
    frames_dir.mkdir(parents=True, exist_ok=True)
    qmp_port = args.qmp_port + index
    command = list(args.command)
    if not any(part.startswith("tcp:127.0.0.1:") for part in command):
        command += ["-qmp", f"tcp:127.0.0.1:{qmp_port},server=on,wait=off"]
    if args.serial:
        command += ["-serial", f"file:{run_dir / 'serial.log'}"]
    if args.serial_socket:
        command += ["-serial", f"unix:{run_dir / 'serial.sock'},server=on,wait=off"]

    process = subprocess.Popen(command, stdout=subprocess.DEVNULL,
                               stderr=open(run_dir / "qemu.stderr", "wb"))
    started = time.time()
    qmp: QMP | None = None
    diagnostics: dict[str, Any] = {}
    reports: list[FrameReport] = []
    errors: list[str] = []
    try:
        if args.late_attach:
            time.sleep(args.late_attach)
        qmp = QMP("127.0.0.1", qmp_port, timeout=args.qmp_wait)
        diagnostics["status"] = qmp.command("query-status")
        diagnostics["display_options"] = qmp.command("query-display-options")
        schema = qmp.command("query-qmp-schema")
        diagnostics["qmp_schema_commands"] = len(schema.get("return", []))
        diagnostics["qtree"] = qmp.hmp("info qtree")
        diagnostics["chardev"] = qmp.hmp("info chardev")
        devices = args.device or graphic_devices(qmp) or [None]
        heads: list[int | None] = list(range(args.heads)) if args.heads > 1 else [0]
        diagnostics["graphic_devices"] = devices
        diagnostics["heads"] = heads

        for at in args.times:
            if not wait_for_time(started, at, process):
                errors.append(f"QEMU exited before {at}s")
                break
            for key_at in args.keys:
                seconds_text, _, key = key_at.partition(":")
                if abs(float(seconds_text) - at) < 1e-6:
                    qmp.command("send-key", {"keys": [{"type": "qcode", "data": key}]})
            reports.extend(capture(qmp, frames_dir, f"t{int(at):03d}", devices, heads, at))
            print(f"[{index:02d}] t+{int(at)}s frames={len(reports)}", flush=True)
    except Exception as error:  # noqa: BLE001 - report every probe failure
        errors.append(f"{type(error).__name__}: {error}")
    finally:
        if qmp is not None:
            qmp.close()
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)

    serial_text = ""
    serial_path = run_dir / "serial.log"
    if serial_path.exists():
        serial_text = serial_path.read_text("utf-8", "replace")[-20000:]
    for phrase in PLACEHOLDER_PHRASES:
        if phrase in serial_text.lower():
            errors.append(f"serial log contains placeholder phrase: {phrase}")

    final_time = args.times[-1] if args.times else 0
    final_reports = [report for report in reports if f"t{int(final_time):03d}" in Path(report.path).name]
    final_valid = any(report.verdict == "valid" for report in final_reports)
    any_placeholder = any(report.verdict == "placeholder" for report in reports)
    any_valid = any(report.verdict == "valid" for report in reports)
    placeholder_reports = [report for report in reports if report.verdict == "placeholder"]
    valid_reports = [report for report in reports if report.verdict == "valid"]
    first_placeholder_at = min((report.at for report in placeholder_reports), default=None)
    last_placeholder_at = max((report.at for report in placeholder_reports), default=None)
    first_valid_at = min((report.at for report in valid_reports), default=None)
    placeholders_after_valid = [
        report.at for report in placeholder_reports
        if first_valid_at is not None and report.at > first_valid_at
    ]

    if args.expect == "valid":
        # A placeholder before the first valid frame is the normal early-boot
        # state. It is only a fault if it persists, appears after a valid
        # frame, or the final checkpoint never becomes valid.
        passed = (final_valid and first_valid_at is not None
                  and not placeholders_after_valid and not errors)
    elif args.expect == "placeholder":
        passed = any_placeholder
    else:
        passed = any_valid
    if args.expect == "valid" and not final_valid:
        errors.append(f"no valid frame at final checkpoint t+{int(final_time)}s")
    if args.expect == "valid" and placeholders_after_valid:
        errors.append(f"placeholder appeared after first valid frame at {placeholders_after_valid}")
    if args.expect == "valid" and any_placeholder and first_valid_at is None:
        errors.append("placeholder persisted and no valid frame ever appeared")

    report = {
        "schema": 1,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "guest": args.guest,
        "index": index,
        "command": command,
        "qemu_version": subprocess.run(["qemu-system-x86_64", "--version"], capture_output=True,
                                       text=True, check=False).stdout.splitlines()[:1],
        "qmp": {key: value for key, value in diagnostics.items() if key != "qtree"},
        "qtree": diagnostics.get("qtree", ""),
        "frames": [asdict(frame) for frame in reports],
        "final_checkpoint": final_time,
        "final_valid": final_valid,
        "any_placeholder": any_placeholder,
        "any_valid": any_valid,
        "first_placeholder_at": first_placeholder_at,
        "last_placeholder_at": last_placeholder_at,
        "first_valid_frame_at": first_valid_at,
        "placeholder_rejections": len(placeholder_reports),
        "valid_frames": len(valid_reports),
        "placeholders_after_valid": placeholders_after_valid,
        "serial_tail": serial_text[-4000:],
        "errors": errors,
        "passed": passed,
    }
    (run_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({"run": index, "passed": passed, "final_valid": final_valid,
                      "placeholder": any_placeholder, "first_valid_frame_at": first_valid_at,
                      "placeholder_rejections": len(placeholder_reports),
                      "frames": len(reports), "errors": errors}, indent=2), flush=True)
    return report


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--guest", default="unknown")
    parser.add_argument("--work", required=True)
    parser.add_argument("--qmp-port", type=int, default=4600)
    parser.add_argument("--times", default="1,5,15,30,60",
                        help="comma-separated seconds from QEMU launch")
    parser.add_argument("--keys", action="append", default=[],
                        help="SECONDS:QCODE, sent at the matching checkpoint")
    parser.add_argument("--device", action="append", default=[],
                        help="graphic device id; repeat for each. Default: discover via info qtree")
    parser.add_argument("--heads", type=int, default=1)
    parser.add_argument("--serial", action="store_true", help="add -serial file:run/serial.log")
    parser.add_argument("--serial-socket", action="store_true")
    parser.add_argument("--late-attach", type=float, default=0)
    parser.add_argument("--qmp-wait", type=float, default=30)
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--expect", choices=("valid", "placeholder", "any"), default="valid")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command and args.command[0] == "--":
        args.command = args.command[1:]
    if not args.command:
        parser.error("put the QEMU command after --")
    args.times = [float(value) for value in args.times.split(",") if value.strip()]

    out_root = Path(args.work)
    out_root.mkdir(parents=True, exist_ok=True)
    reports = [run_once(args, index, out_root) for index in range(1, args.repeat + 1)]
    summary = {
        "schema": 1,
        "guest": args.guest,
        "runs": len(reports),
        "passed": all(report["passed"] for report in reports),
        "placeholder_runs": sum(1 for report in reports if report["any_placeholder"]),
        "valid_runs": sum(1 for report in reports if report["any_valid"]),
        "reports": [f"run-{index:02d}/report.json" for index in range(1, len(reports) + 1)],
    }
    (out_root / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(summary, indent=2))
    return 0 if summary["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
