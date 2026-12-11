#!/usr/bin/env python3
"""Boot one prepared ROM, capture a frame every 15s, and prove the stages.

This is the CI counterpart of the app's phase tracker. It never reports success
from a non-black heuristic alone: a real classified UI frame is required.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from display_probe import QMP, capture, classify, graphic_devices  # noqa: E402
from framebuffer_evidence import read_evidence  # noqa: E402

STAGES = [
    "serial", "kernel", "init", "servicemanager", "zygote",
    "surfaceflinger", "boot_completed", "launcher",
]


def free_port(start: int = 4600) -> int:
    for port in range(start, start + 200):
        with socket.socket() as sock:
            try:
                sock.bind(("127.0.0.1", port))
                return port
            except OSError:
                continue
    raise RuntimeError("no free QMP port")


def sha256(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def qemu_command(prepared: dict[str, Any], rom: Path, work: Path, qmp_port: int, vnc_port: int) -> list[str]:
    arch = prepared.get("architecture", "arm")
    arm = arch in ("arm", "arm64")
    binary = "qemu-system-aarch64" if arm else "qemu-system-x86_64"
    machine = prepared.get("machine") or ("virt" if arm else "pc")
    if arm and "highmem" not in machine:
        machine += ",highmem=off"
    cpu = prepared.get("cpu") or ("cortex-a15" if arch == "arm" else "max")
    memory = max(256, int(prepared.get("memory_mb") or 1024))
    cores = max(1, int(prepared.get("cpu_cores") or 4))
    command = [
        binary,
        "-machine", machine,
        "-accel", "tcg,thread=multi,tb-size=256",
        "-cpu", cpu,
        "-smp", str(cores),
        "-m", str(memory),
        "-rtc", "clock=host",
        "-nodefaults",
        "-vga", "none",
        "-display", "none",
        "-vnc", f"127.0.0.1:{vnc_port - 5900}",
        "-qmp", f"tcp:127.0.0.1:{qmp_port},server=on,wait=off",
        *(["-gdb", f"tcp:127.0.0.1:{os.environ['AEMU_GDB_PORT']}"] if os.environ.get("AEMU_GDB_PORT") else []),
        "-serial", f"file:{work / 'serial.log'}",
        "-monitor", "none",
        "-no-reboot",
        "-device", "qemu-xhci",
        "-device", "usb-tablet",
    ]
    display = prepared.get("display_device") or ("virtio-gpu-pci,id=video0" if arm else "VGA,id=video0")
    width, height = prepared.get("width") or 0, prepared.get("height") or 0
    if width > 0 and height > 0 and "virtio-gpu" in display and "xres=" not in display:
        display += f",xres={width},yres={height}"
    command += ["-device", display]
    if prepared.get("is_direct_iso"):
        command += ["-cdrom", str(rom), "-boot", "d"]
        return command
    system = prepared.get("system_image")
    if system:
        command += [
            "-drive", f"file={system},if=none,id=system,format=raw,readonly=on",
            "-device", "virtio-blk-pci,drive=system",
        ]
    data = prepared.get("data_image")
    if data:
        command += [
            "-drive", f"file={data},if=none,id=data,format=raw,cache=writethrough",
            "-device", "virtio-blk-pci,drive=data",
        ]
    evidence = work / "evidence.raw"
    if not evidence.exists():
        with evidence.open("wb") as handle:
            handle.truncate(32 * 1024 * 1024)
    command += [
        "-drive", f"file={evidence},if=none,id=evidence,format=raw,cache=writethrough",
        "-device", "virtio-blk-pci,drive=evidence",
    ]
    kernel = prepared.get("kernel") or prepared.get("kernel_path")
    if kernel:
        command += ["-kernel", kernel]
    if prepared.get("initrd"):
        command += ["-initrd", prepared["initrd"]]
    if prepared.get("cmdline"):
        # Keep the guest's UI visible: kernel printk on tty0 overwrites the
        # Android framebuffer with console text and hides a real SurfaceFlinger
        # frame. Serial output stays on ttyAMA0 for the evidence log.
        cmdline = re.sub(r"\bconsole=tty0\b", "", prepared["cmdline"])
        cmdline = re.sub(r"\s+", " ", cmdline).strip()
        if "aemu.fb.pan=1" not in cmdline:
            cmdline = (cmdline + " aemu.fb.pan=1").strip()
        if "aemu.evidence=1" not in cmdline:
            cmdline = (cmdline + " aemu.evidence=1").strip()
        command += ["-append", cmdline]
    return command


def parse_heartbeat(line: str) -> dict[str, Any] | None:
    match = re.search(
        r"AEMU: alive uptime=(\d+).*?zygote=(\w+).*?servicemanager=(\w+).*?surfaceflinger=(\w+)(?:.*?media=(\w+))?",
        line,
    )
    if not match:
        return None
    return {
        "uptime": int(match.group(1)),
        "zygote": match.group(2) == "up",
        "servicemanager": match.group(3) == "up",
        "surfaceflinger": match.group(4) == "up",
        "media": (match.group(5) or "down") == "up",
    }


def progress_marker(line: str) -> str | None:
    patterns = (
        (r"dexopt|dex2oat|DexOpt", "dexopt"),
        (r"Scanning package|PackageManager.*scan|scanning .*apk", "package-scan"),
        (r"package count|packages:|Installed .*packages", "package-count"),
        (r"system_server|system server", "system-server"),
        (r"AudioFlinger|AudioPolicyService|mediaserver", "audio"),
        (r"bootanim|boot animation", "boot-animation"),
        (r"Displayed .*launcher|mCurrentFocus.*launcher|launcher.*Displayed", "launcher"),
        (r"sys.boot_completed=1", "boot-completed"),
    )
    for pattern, name in patterns:
        if re.search(pattern, line, re.I):
            return name
    return None



def parse_zygote_evidence(serial: str) -> dict[str, Any] | None:
    """Decode init wait status and the fatal-signal block for zygote/app_process."""
    lines = serial.splitlines()
    status_re = re.compile(r"(?i)(?:waitpid returned pid\s*(\d+),?\s*)?status\s*=\s*([0-9a-f]{4,8})")
    status_index = None
    raw_status = None
    pid = None
    for index, line in enumerate(lines):
        match = status_re.search(line)
        if not match:
            continue
        window = "\n".join(lines[max(0, index - 8):index + 4])
        if not re.search(r"(?i)zygote|app_process", window):
            continue
        status_index = index
        pid = int(match.group(1)) if match.group(1) else None
        raw_status = match.group(2)
        break
    exec_failure = any("app_process" in line.lower() and ("cannot execve" in line.lower() or "exec failed" in line.lower())
                       for line in lines)
    if status_index is None and not exec_failure:
        return None

    evidence: dict[str, Any] = {
        "process_name": "zygote", "pid": pid, "raw_status": raw_status,
        "signal": None, "exit_code": None, "core_dumped": False,
        "exec_failure": exec_failure, "phase": "unknown",
        "fault_signal": None, "fault_address": None, "fault_pc": None,
        "fault_lr": None, "fault_mapping": None, "last_logcat": [], "environment": {},
    }
    if raw_status:
        value = int(raw_status, 16)
        if value & 0x7F == 0:
            evidence["exit_code"] = (value >> 8) & 0xFF
        else:
            evidence["signal"] = value & 0x7F
            evidence["core_dumped"] = bool(value & 0x80)
        if evidence["exit_code"] == 127:
            evidence["exec_failure"] = True
    if status_index is not None:
        before = "\n".join(lines[:status_index])
        if re.search(r"(?i)Preloaded|preloaded", before):
            evidence["phase"] = "after-preload"
        elif re.search(r"(?i)Preloading classes", before):
            evidence["phase"] = "during-preload"
        else:
            evidence["phase"] = "before-preload"

    for line in lines:
        fatal = re.search(r"(?i)Fatal signal\s+(\d+)\s*\(([^)]+)\)", line)
        if fatal:
            evidence["fault_signal"] = fatal.group(2)
            break
    def first_hex(pattern: str):
        for line in lines:
            match = re.search(pattern, line, re.I)
            if match:
                return int(match.group(1).replace("0x", ""), 16)
        return None
    evidence["fault_address"] = first_hex(r"(?:fault addr|fault address)\s*[:=]?\s*(0x[0-9a-f]+|[0-9a-f]{8})")
    evidence["fault_pc"] = first_hex(r"(?:PC is at|pc\s*[:=])\s*(0x[0-9a-f]+|[0-9a-f]{8})")
    evidence["fault_lr"] = first_hex(r"(?:LR is at|lr\s*[:=])\s*(0x[0-9a-f]+|[0-9a-f]{8})")
    mapping = re.search(r"(/system/(?:bin|lib)/[^\s()]+|/[^\s()]+\.so)", serial)
    evidence["fault_mapping"] = mapping.group(1) if mapping else None

    start = None
    for index, line in enumerate(lines):
        if re.search(r"(?i)starting\s+['\"]?(zygote|app_process[0-9]*)['\"]?", line):
            start = index
    selected = lines[start:] if start is not None else lines[-120:]
    evidence["last_logcat"] = [line for line in selected if re.search(
        r"(?i)fatal signal|zygote|dalvik|androidruntime|binder|debug|backtrace|tombstone", line)][-80:]
    for line in lines:
        lower = line.lower()
        if "/dev/socket" in lower:
            evidence["environment"]["sockets"] = line
        if "/data/dalvik-cache" in lower:
            evidence["environment"]["dalvik-cache"] = line
        if "memtotal" in lower or "memavailable" in lower:
            evidence["environment"]["meminfo"] = line
        if "dalvik.vm." in lower or "ro.build.version.sdk" in lower:
            evidence["environment"]["property"] = line
    return evidence


def classify_zygote(evidence: dict[str, Any], serial: str) -> tuple[str, str]:
    lower = serial.lower()
    tail = " | ".join(evidence.get("last_logcat", [])[-6:])
    if evidence.get("exec_failure") or evidence.get("exit_code") == 127:
        return "zygote-exec-failure", f"app_process could not be executed (exit 127). {tail}"
    if evidence.get("signal") == 9 and any(token in lower for token in (
            "lowmemorykiller", "oom-kill", "killed process", "out of memory")):
        return "zygote-oom", f"Zygote was killed by the guest OOM killer. {tail}"
    if any(token in lower for token in ("linearalloc", "dalvikvm-heap")) or (
            "ashmem" in lower and "mmap" in lower) or ("dalvik" in lower and "out of memory" in lower):
        return "zygote-dalvik-heap", f"Zygote failed in Dalvik heap setup. {tail}"
    if "dalvik-cache" in lower and any(token in lower for token in ("dexopt", "dex2oat", "failed", "corrupt")):
        return "zygote-dexopt-failure", f"Zygote failed while using /data/dalvik-cache. {tail}"
    if "/dev/socket/zygote" in lower or "binder_transaction" in lower or ("binder" in lower and "failed" in lower):
        return "zygote-binder-failure", f"Zygote failed while setting up binder/sockets. {tail}"
    if evidence.get("signal") == 6:
        return "zygote-abort", f"Zygote aborted (SIGABRT). {tail}"
    if evidence.get("signal") in (7, 11):
        return "zygote-segv", f"Zygote faulted (signal {evidence.get('signal')}). {tail}"
    if evidence.get("exit_code") is not None:
        return "zygote-exit", f"Zygote exited with status {evidence.get('exit_code')}. {tail}"
    return "zygote-died", f"Zygote stopped without a decodable status. {tail}"

def classify_failure(serial: str, stage: str, frame_verdict: str | None,
                     elapsed: float, frames: list[dict[str, Any]]) -> tuple[str, str]:
    lower = serial.lower()
    lines = [line for line in serial.splitlines() if line.strip()]
    tail = " | ".join(lines[-8:])
    if not serial.strip():
        return "kernel-never-started", "No serial byte appeared before the timeout."
    if "kernel panic" in lower or "panic - not syncing" in lower:
        return "kernel-panic", f"Kernel panic: {lines[-1] if lines else 'no panic line'}"
    zygote_evidence = parse_zygote_evidence(serial)
    if zygote_evidence and (zygote_evidence.get("exec_failure") or zygote_evidence.get("signal") is not None
                            or (zygote_evidence.get("exit_code") not in (None, 0))):
        return classify_zygote(zygote_evidence, serial)
    zygote_fault = re.search(r"(zygote|app_process)[^\n]*(unhandled page fault|fatal signal|SIGSEGV)|Comm: zygote[^\n]*", serial, re.I)
    if zygote_fault:
        return "zygote-died", f"Zygote/app_process faulted before the launcher: {zygote_fault.group(0).strip()}. Last: {tail}"
    sf_fault = re.search(r"surfaceflinger[^\n]*(unhandled page fault|fatal signal|SIGSEGV)|Comm: surfaceflinger[^\n]*", serial, re.I)
    if sf_fault:
        return "surfaceflinger-died", f"SurfaceFlinger faulted before drawing: {sf_fault.group(0).strip()}. Last: {tail}"
    critical = re.search(r"(servicemanager|surfaceflinger|zygote|mediaserver)[^\n]*(unhandled page fault|fatal signal|SIGSEGV)", serial, re.I)
    if critical:
        pc = re.search(r"\bpc[\s:=]+(0x[0-9a-f]+|[0-9a-f]{8})", lower)
        mapping = re.search(r"(/system/(?:bin|lib)/[^\s()]+|/[^\s()]+\.so)", serial)
        detail = "Native service SIGSEGV"
        if pc:
            detail += f", PC {pc.group(1)}"
        if mapping:
            detail += f", mapping {mapping.group(1)}"
        return "native-services-segfault", detail + f". Last: {tail}"
    if any(token in lower for token in ("gralloc", "hwc", "egl", "pmem", "ion_alloc")):
        return "gralloc-hwc-egl-init-failure", f"Graphics init failure. Last: {tail}"
    if ("fbio" in lower) or ("fb0" in lower and any(token in lower for token in ("ioctl", "invalid argument", "cannot"))):
        return "fb-ioctl-failure", f"Framebuffer ioctl failure. Last: {tail}"
    if any(token in lower for token in ("out of memory", "lowmemorykiller", "oom-kill", "killed process")):
        return "out-of-memory", f"Guest OOM. Last: {tail}"
    if any(token in lower for token in ("restarting system", "reboot: restarting", "sys.powerctl")):
        return "guest-requested-reboot", f"Guest requested reboot. Last: {tail}"
    if frame_verdict == "kernelConsole":
        return "kernel-console-only", "Only kernel text was visible; SurfaceFlinger never drew an Android frame."
    if frame_verdict in ("low-information", "uniform"):
        return "low-information-frame", f"The display stayed at a {frame_verdict} frame; no Android UI was drawn."
    return "boot-timeout", f"No launcher frame after {int(elapsed)}s at stage {stage}. Last: {tail}"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--prepared", type=Path, required=True)
    parser.add_argument("--rom", type=Path, required=True)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--timeout", type=float, default=900)
    parser.add_argument("--stall-seconds", type=float, default=300)
    parser.add_argument("--progress-interval", type=float, default=15)
    parser.add_argument("--expected", default="boots-to-launcher")
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID", "local"))
    parser.add_argument("--graphics-stage", default="baseline")
    args = parser.parse_args()

    prepared = json.loads(args.prepared.read_text())
    work = args.work
    work.mkdir(parents=True, exist_ok=True)
    frames_dir = work / "frames"
    frames_dir.mkdir(parents=True, exist_ok=True)
    serial_path = work / "serial.log"
    serial_path.unlink(missing_ok=True)
    qmp_port, vnc_port = free_port(), 5901 + (os.getpid() % 90)
    command = qemu_command(prepared, args.rom, work, qmp_port, vnc_port)
    started = time.monotonic()
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=open(work / "qemu.stderr", "wb"))
    stages: dict[str, float] = {}
    alive_since: dict[str, float] = {}
    alive_seconds: dict[str, float] = {}
    frames: list[dict[str, Any]] = []
    hashes: list[str] = []
    last_heartbeat: dict[str, Any] | None = None
    boot_completed = False
    launcher = False
    error = None
    qmp: QMP | None = None
    next_capture = 0.0
    last_stage = "serial"
    progress_at = started
    last_serial_len = 0
    last_progress_print = 0.0
    last_marker: str | None = None
    markers: list[dict[str, Any]] = []
    marker_seen: set[str] = set()
    phase_timings: dict[str, float] = {}
    stalled = False
    hard_timeout = False

    try:
        qmp = QMP("127.0.0.1", qmp_port, timeout=30)
        devices = graphic_devices(qmp) or [None]
        while time.monotonic() - started < args.timeout:
            elapsed = time.monotonic() - started
            serial = serial_path.read_text("utf-8", "replace") if serial_path.exists() else ""
            lower = serial.lower()
            if len(serial) > last_serial_len:
                progress_at = elapsed
                last_serial_len = len(serial)
            for line in serial.splitlines()[-40:]:
                marker = progress_marker(line)
                if marker and marker not in marker_seen:
                    marker_seen.add(marker)
                    last_marker = marker
                    phase_timings.setdefault(marker, round(elapsed, 3))
                    markers.append({"name": marker, "at": round(elapsed, 3), "line": line[:300]})
                    progress_at = elapsed
            if serial.strip() and "serial" not in stages:
                stages["serial"] = round(elapsed, 3)
            if ("linux version" in lower or "aemu-init: stage=userspace" in lower) and "kernel" not in stages:
                stages["kernel"] = round(elapsed, 3)
            if ("init: init first stage" in lower or "aemu-init: stage=exec-userspace" in lower or "init: starting service" in lower) and "init" not in stages:
                stages["init"] = round(elapsed, 3)
            if "servicemanager" in lower and "servicemanager" not in stages:
                stages["servicemanager"] = round(elapsed, 3)
            for line in serial.splitlines()[-8:]:
                heartbeat = parse_heartbeat(line)
                if heartbeat:
                    last_heartbeat = heartbeat
                    for name in ("zygote", "surfaceflinger", "media"):
                        if heartbeat[name] and name not in alive_since:
                            alive_since[name] = elapsed
                        if heartbeat[name]:
                            alive_seconds[name] = max(alive_seconds.get(name, 0), elapsed - alive_since[name])
            if "zygote" in lower and "zygote" not in stages:
                stages["zygote"] = round(elapsed, 3)
            if "surfaceflinger" in lower and "surfaceflinger" not in stages:
                stages["surfaceflinger"] = round(elapsed, 3)
            if "sys.boot_completed=1" in serial or "BOOT_COMPLETED" in serial:
                boot_completed = True
                stages.setdefault("boot_completed", round(elapsed, 3))
            if re.search(r"(Displayed .*(launcher|home)|mCurrentFocus.*(launcher|home)|ActivityManager.*launcher|launcher.*Displayed)", serial, re.I):
                launcher = True
                stages.setdefault("launcher", round(elapsed, 3))
            if "launcher" in stages:
                last_stage = "launcher"
            elif "boot_completed" in stages:
                last_stage = "boot_completed"
            elif "surfaceflinger" in stages:
                last_stage = "surfaceflinger"
            elif "zygote" in stages:
                last_stage = "zygote"
            elif "servicemanager" in stages:
                last_stage = "servicemanager"
            elif "init" in stages:
                last_stage = "init"
            elif "kernel" in stages:
                last_stage = "kernel"
            if last_stage != "serial" and last_stage not in phase_timings:
                phase_timings[last_stage] = round(elapsed, 3)

            if elapsed >= next_capture:
                next_capture = elapsed + 15
                try:
                    reports = capture(qmp, frames_dir, f"t{int(elapsed):04d}", devices, [0], elapsed)
                except Exception as exc:  # noqa: BLE001 - a failed capture is evidence
                    reports = []
                    error = f"frame capture failed: {exc}"
                for report in reports:
                    frames.append({
                        "at": report.at, "png": report.png, "verdict": report.verdict,
                        "width": report.width, "height": report.height,
                        "non_dark": report.non_dark_pixels, "colors": report.unique_colors,
                        "variance": report.variance, "reason": report.reason,
                    })
                    if report.verdict == "valid":
                        hashes.append(sha256(Path(report.png)))
                        progress_at = elapsed

            if elapsed - last_progress_print >= args.progress_interval:
                last_progress_print = elapsed
                print(
                    f"AEMU progress t={elapsed:.0f}s stage={last_stage} "
                    f"serial_bytes={len(serial)} marker={last_marker or 'none'}",
                    flush=True,
                )
            if boot_completed and alive_seconds.get("zygote", 0) >= 60 and alive_seconds.get("surfaceflinger", 0) >= 60 and len(set(hashes)) >= 2:
                break
            if elapsed - progress_at > args.stall_seconds:
                stalled = True
                error = (f"progress stalled for {elapsed - progress_at:.0f}s "
                         f"(limit {args.stall_seconds:.0f}s), last marker={last_marker or 'none'}")
                break
            if process.poll() is not None:
                break
            time.sleep(0.5)
    except Exception as exc:  # noqa: BLE001 - report CI-visible failure
        error = f"{type(exc).__name__}: {exc}"
    finally:
        if qmp is not None:
            try:
                qmp.command("quit")
            except Exception:
                pass
            qmp.close()
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)

    serial = serial_path.read_text("utf-8", "replace") if serial_path.exists() else ""
    elapsed = time.monotonic() - started
    guest_fb = read_evidence(work / "evidence.raw", work / "guest-fb")
    guest_valid_frames = []
    try:
        from PIL import Image
        for entry in guest_fb.get("slots", []):
            if not entry.get("png"):
                continue
            report = classify(Image.open(entry["png"]).convert("RGB"), "")
            entry["verdict"] = report["verdict"]
            entry["reason"] = report["reason"]
            if report["verdict"] == "valid":
                guest_valid_frames.append(entry)
    except Exception as exc:  # noqa: BLE001 - evidence parsing is diagnostic
        guest_fb["classify_error"] = f"{type(exc).__name__}: {exc}"
    valid_frames = [frame for frame in frames if frame["verdict"] == "valid"]
    frame_changed = len(set(hashes)) >= 2
    proof = (boot_completed or launcher) and len(valid_frames) >= 1 and (frame_changed or launcher)
    stages["zygote_alive_60s"] = round(alive_seconds.get("zygote", 0), 3)
    stages["surfaceflinger_alive_60s"] = round(alive_seconds.get("surfaceflinger", 0), 3)
    stages["mediaserver_alive_60s"] = round(alive_seconds.get("media", 0), 3)
    vnc_valid = bool(valid_frames)
    guest_valid = bool(guest_valid_frames)
    if guest_valid and not vnc_valid:
        framebuffer_verdict = "guest-has-pixels-vnc-blank"
    elif guest_valid and vnc_valid:
        framebuffer_verdict = "guest-and-vnc-visible"
    elif guest_fb.get("valid_slots"):
        framebuffer_verdict = "guest-framebuffer-blank"
    else:
        framebuffer_verdict = "no-guest-framebuffer"
    if proof:
        status, cause, detail = "passed", None, "Launcher frame and boot completion observed."
    elif args.expected.startswith("unsupported:"):
        status, cause, detail = "unsupported", args.expected.split(":", 1)[1], "Expected unsupported ROM did not boot."
    else:
        status = "failed"
        if stalled:
            cause, detail = "progress-stalled", error or "Boot progress stopped advancing."
        else:
            cause, detail = classify_failure(
                serial, last_stage, frames[-1]["verdict"] if frames else None, elapsed, frames
            )
        if cause in ("boot-timeout", "low-information-frame", "kernel-console-only"):
            if framebuffer_verdict == "guest-has-pixels-vnc-blank":
                cause = "display-flush-path-broken"
                detail = ("The guest framebuffer contains pixels but the VNC/QMP scanout stayed blank; "
                          "fix deferred-IO/dirty-page flushing or the scanout path.")
            elif framebuffer_verdict == "guest-framebuffer-blank":
                cause = "guest-not-drawing"
                detail = ("The guest framebuffer itself is blank/low-information; SurfaceFlinger or "
                          "bootanimation is not drawing, or the fb format/stride is wrong.")
    if proof and args.expected.startswith("unsupported:"):
        status, cause, detail = "unexpected-pass", None, "Unsupported ROM started booting; manifest needs review."
    result = {
        "schema": 1,
        "id": args.rom.stem,
        "run_id": args.run_id,
        "expected_result": args.expected,
        "status": status,
        "stage": last_stage,
        "stages": stages,
        "phase_timings": phase_timings,
        "progress": {
            "last_marker": last_marker,
            "markers": markers,
            "last_progress_seconds": round(progress_at - started, 3),
            "stalled": stalled,
            "stall_limit_seconds": args.stall_seconds,
            "hard_timeout": hard_timeout,
        },
        "elapsed_seconds": round(elapsed, 3),
        "boot_completed": boot_completed,
        "launcher_activity": launcher,
        "zygote_alive_seconds": round(alive_seconds.get("zygote", 0), 3),
        "surfaceflinger_alive_seconds": round(alive_seconds.get("surfaceflinger", 0), 3),
        "mediaserver_alive_seconds": round(alive_seconds.get("media", 0), 3),
        "frames": frames,
        "guest_framebuffer": guest_fb,
        "guest_framebuffer_verdict": framebuffer_verdict,
        "guest_valid_frame_count": len(guest_valid_frames),
        "valid_frame_count": len(valid_frames),
        "frame_changed": frame_changed,
        "cause": cause,
        "detail": detail,
        "graphics_stage": args.graphics_stage,
        "zygote_evidence": parse_zygote_evidence(serial),
        "error": error,
        "serial_tail": serial[-4000:],
    }
    (work / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps({key: result[key] for key in ("status", "stage", "cause", "valid_frame_count", "frame_changed", "elapsed_seconds")}, indent=2))
    return 0 if status in ("passed", "unsupported") else 1


if __name__ == "__main__":
    sys.exit(main())
