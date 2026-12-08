#!/usr/bin/env python3
"""Unit tests for the fail-closed ROM manifest, planner and frame classifier."""
from __future__ import annotations

import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from display_probe import classify, frame_acceptable  # noqa: E402
from framebuffer_evidence import HEADER, HEADER_SIZE, SLOT_SIZE, read_evidence  # noqa: E402
from rom_boot_proof import classify_zygote, parse_zygote_evidence, qemu_command  # noqa: E402
from rom_matrix import load_manifest, plan, selected  # noqa: E402


class ManifestTests(unittest.TestCase):
    def test_manifest_has_every_catalog_rom_and_required_legacy_roms(self) -> None:
        manifest = load_manifest(ROOT / "ci/roms.manifest.json")
        catalog = json.loads((ROOT / "ios/AEmulatorApp/Resources/rom-catalog.json").read_text())["roms"]
        self.assertEqual(len(manifest["roms"]), len(catalog) + 2)
        ids = {item["id"] for item in manifest["roms"]}
        self.assertIn("legacy-novara-os-p500", ids)
        self.assertIn("legacy-htc-desire-hd-cm7", ids)

    def test_sources_are_public_store_or_local_and_public_urls_have_no_credentials(self) -> None:
        manifest = load_manifest(ROOT / "ci/roms.manifest.json")
        for item in manifest["roms"]:
            source = item["source"]
            self.assertIn(source["type"], {"public", "store", "local"})
            if source["type"] == "public":
                self.assertTrue(source["url"].startswith(("http://", "https://")))
                self.assertNotIn("@", source["url"].split("://", 1)[1].split("/", 1)[0])

    def test_smoke_has_one_rom_per_category_plus_novara_and_cm7(self) -> None:
        manifest = load_manifest(ROOT / "ci/roms.manifest.json")
        smoke = selected(manifest, "smoke")
        self.assertEqual(len(smoke), 15)
        self.assertEqual(len({item["category"] for item in smoke}), 13)
        ids = {item["id"] for item in smoke}
        self.assertIn("legacy-novara-os-p500", ids)
        self.assertIn("legacy-htc-desire-hd-cm7", ids)

    def test_plan_shards_cover_every_selected_rom_exactly_once(self) -> None:
        manifest = load_manifest(ROOT / "ci/roms.manifest.json")
        groups = plan(manifest, "smoke", 4)
        ids = [ident for group in groups for ident in group["ids"]]
        self.assertEqual(sorted(ids), sorted(item["id"] for item in selected(manifest, "smoke")))


class FrameTests(unittest.TestCase):
    def test_full_height_monochrome_text_is_kernel_console_not_a_launcher(self) -> None:
        from PIL import Image, ImageDraw
        image = Image.new("RGB", (640, 480), "black")
        draw = ImageDraw.Draw(image)
        for y in range(0, 480, 12):
            draw.text((4, y), "unhandled page fault  PC is at 0xafd12180", fill="white")
        report = classify(image, "unhandled page fault PC is at 0xafd12180")
        self.assertEqual(report["verdict"], "kernelConsole")

    def test_vnc_transport_smoke_accepts_console_but_android_gate_does_not(self) -> None:
        self.assertTrue(frame_acceptable("valid"))
        self.assertFalse(frame_acceptable("kernelConsole"))
        self.assertTrue(frame_acceptable("kernelConsole", allow_console=True))
        for verdict in ("blank", "uniform", "placeholder", "low-information"):
            self.assertFalse(frame_acceptable(verdict, allow_console=True))

    def test_colourful_ui_is_a_valid_frame(self) -> None:
        from PIL import Image, ImageDraw
        image = Image.new("RGB", (640, 480), (30, 90, 160))
        draw = ImageDraw.Draw(image)
        draw.rectangle((20, 20, 620, 120), fill=(240, 180, 20))
        draw.ellipse((100, 200, 300, 400), fill=(220, 40, 60))
        report = classify(image, "")
        self.assertEqual(report["verdict"], "valid")


class FramebufferEvidenceTests(unittest.TestCase):
    def test_guest_fb_slot_is_converted_to_png(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            evidence = root / "evidence.raw"
            width, height = 4, 2
            pixels = bytes([0, 0, 255, 255] * width * height)  # BGRA red
            header = HEADER.pack(
                b"AEMUFB1\0", 1, width, height, width * 4, 32, len(pixels),
                16, 8, 0, 24, 123, 0, 0,
            )
            with evidence.open("wb") as handle:
                handle.truncate(SLOT_SIZE * 2)
                handle.seek(0)
                handle.write(header + b"\0" * (HEADER_SIZE - len(header)) + pixels)
            result = read_evidence(evidence, root / "out")
            self.assertEqual(result["valid_slots"], 1)
            entry = result["slots"][0]
            self.assertEqual((entry["width"], entry["height"]), (width, height))
            self.assertTrue(Path(entry["png"]).exists())
            from PIL import Image
            self.assertEqual(Image.open(entry["png"]).convert("RGB").getpixel((0, 0)), (255, 0, 0))

    def test_missing_magic_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            evidence = Path(temp) / "evidence.raw"
            evidence.write_bytes(b"\0" * (HEADER_SIZE * 2))
            result = read_evidence(evidence)
            self.assertEqual(result["valid_slots"], 0)
            self.assertIn("no AEMUFB1 slot", result["error"])


class ZygoteEvidenceTests(unittest.TestCase):
    def test_wait_status_and_fatal_signal_are_decoded(self) -> None:
        serial = "\n".join([
            "init: starting 'zygote'",
            "Preloading classes...",
            "Preloaded 1200 classes",
            "init: waitpid returned pid 104, status = 0000000b",
            "Fatal signal 11 (SIGSEGV) at 0x00000008, thread 104 (zygote)",
            "PC is at 0x40001234",
            "/system/lib/libc.so",
        ])
        evidence = parse_zygote_evidence(serial)
        self.assertIsNotNone(evidence)
        self.assertEqual(evidence["signal"], 11)
        self.assertEqual(evidence["phase"], "after-preload")
        self.assertEqual(evidence["fault_pc"], 0x40001234)
        self.assertEqual(classify_zygote(evidence, serial)[0], "zygote-segv")

    def test_exec_failure_is_exit_127(self) -> None:
        serial = "\n".join([
            "init: starting 'zygote'",
            "init: cannot execve('/system/bin/app_process'): Permission denied",
            "init: waitpid returned pid 101, status = 00007f00",
        ])
        evidence = parse_zygote_evidence(serial)
        self.assertEqual(evidence["exit_code"], 127)
        self.assertTrue(evidence["exec_failure"])
        self.assertEqual(classify_zygote(evidence, serial)[0], "zygote-exec-failure")


class ProofHarnessTests(unittest.TestCase):
    def test_evidence_disk_and_cmdline_are_added(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            prepared = {
                "architecture": "arm", "machine": "virt", "cpu": "cortex-a15",
                "memory_mb": 512, "cpu_cores": 2, "system_image": str(work / "system.img"),
                "data_image": str(work / "data.img"), "kernel": str(work / "zImage"),
                "initrd": str(work / "initrd"), "cmdline": "console=ttyAMA0 console=tty0",
            }
            command = qemu_command(prepared, work / "rom.zip", work, 4700, 5901)
            self.assertIn("aemu.evidence=1", " ".join(command))
            self.assertIn("aemu.fb.pan=1", " ".join(command))
            self.assertNotIn("console=tty0", " ".join(command))
            self.assertTrue((work / "evidence.raw").exists())
            self.assertEqual((work / "evidence.raw").stat().st_size, 32 * 1024 * 1024)
            self.assertTrue(any("id=evidence" in part for part in command))


class WorkflowTests(unittest.TestCase):
    def test_ios_build_only_produces_a_validated_unsigned_ipa(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/ios-build.yml").read_text())
        jobs = workflow["jobs"]
        self.assertNotIn("build-signed-ipa", jobs)
        self.assertNotIn("sign", workflow.get(True, {}) or {})
        steps = jobs["build-unsigned-ipa"]["steps"]
        text = "\n".join(str(step.get("run", "")) for step in steps)
        self.assertIn("Payload/AEmulator.app/AEmulator", text)
        self.assertIn("Payload/AEmulator.app/Info.plist", text)
        self.assertIn("Payload/AEmulator.app/vmlinuz-arm32", text)
        self.assertIn("Payload/AEmulator.app/aemu-init", text)
        self.assertIn("Payload/AEmulator.app/init.rc", text)
        self.assertIn("Payload/AEmulator.app/rom-catalog.json", text)
        self.assertIn("qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu", text)
        self.assertIn("virglrenderer.1.framework/virglrenderer.1", text)
        self.assertIn("_CodeSignature", text)
        self.assertIn("embedded.mobileprovision", text)
        self.assertIn("AEmulator-unsigned.ipa", text)
        self.assertNotIn("BUILD_CERTIFICATE_BASE64", text)


class ArmForkTLSTest(unittest.TestCase):
    def test_patch_and_fixture(self):
        source = (ROOT / "scripts/patch-arm32-fbdev.py").read_text()
        self.assertIn("current_thread_info()->tp_value[0]", source)
        self.assertIn("CLONE_SETTLS", source)
        fixture = ROOT / "native/arm32_init/tls_fork_fixture.c"
        self.assertTrue(fixture.exists())
        self.assertIn("errno = ENOENT", fixture.read_text())

    def test_fb_patch_records_stall_evidence(self):
        source = (ROOT / "scripts/patch-arm32-fbdev.py").read_text()
        self.assertIn("aemu-fb: write", source)
        self.assertIn("aemu-fb: pan", source)
        self.assertIn("div_u64(ktime_get_ns() - started, 1000)", source)

    def test_zygote_waits_for_surfaceflinger_control_block(self):
        source = (ROOT / "native/arm32_init/aemu_init.c").read_text()
        self.assertIn("process_maps_contains", source)
        self.assertIn("Client control-block", source)
        self.assertIn("aemu.display.ready3", source)
        self.assertNotIn("service check SurfaceFlinger", source)


if __name__ == "__main__":
    unittest.main()
