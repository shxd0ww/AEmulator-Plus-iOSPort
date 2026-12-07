#!/usr/bin/env python3
"""Unit tests for the fail-closed ROM manifest, planner and frame classifier."""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from display_probe import classify  # noqa: E402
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

    def test_colourful_ui_is_a_valid_frame(self) -> None:
        from PIL import Image, ImageDraw
        image = Image.new("RGB", (640, 480), (30, 90, 160))
        draw = ImageDraw.Draw(image)
        draw.rectangle((20, 20, 620, 120), fill=(240, 180, 20))
        draw.ellipse((100, 200, 300, 400), fill=(220, 40, 60))
        report = classify(image, "")
        self.assertEqual(report["verdict"], "valid")


if __name__ == "__main__":
    unittest.main()
