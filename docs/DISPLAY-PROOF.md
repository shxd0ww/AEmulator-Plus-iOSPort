# Display proof

This is the evidence for the "real pixels, not QEMU's placeholder" acceptance
criterion. The old smoke test counted non-black pixels and reported success on
QEMU's placeholder surface. That is why an earlier run could be green while the
guest never produced a frame.

## Root cause of the false positive

`DisplayFrameClassifier` and `scripts/display_probe.py` now reject the QEMU
placeholder explicitly:

- OCR matches `Guest has not initialized the display (yet).`
- OCR matches `Display output is not active.`
- OCR matches `This QEMU has no graphic display device.`
- The frame is a small, centred text block with no page-sized content.
- The frame is blank, near-uniform, or has no guest-like edge structure.

The old gate is reproduced in
`docs/evidence/display/old-gate-false-positive.json`: the 640×480
"Guest has not initialized the display (yet)." capture has **1044** non-black
pixels, which passes the old `> 1000` threshold. The new negative test fails the
run with `placeholder was captured; treating the run as failed`.

## Captures

All captures are real QEMU output. The two placeholder captures were made by
starting QEMU frozen (`-S`) or without a graphic device. The
`placeholder-display-output-not-active` image is a rendered reference for the
third QEMU string (the string is in QEMU's `ui/console.c`); the other two are
literal QEMU framebuffer captures. The PNG and SHA-256 for every file are in
`docs/evidence/display/manifest.json`.

| Guest / path | Result | Evidence |
| --- | --- | --- |
| QEMU frozen, VGA, no guest | **placeholder rejected** | `placeholder-guest-not-initialized-640x480.png`; `negative-placeholder-gate-report.json` |
| QEMU with no graphic device | **placeholder rejected** | `placeholder-no-graphic-device-640x480.png` |
| Alpine aarch64 direct kernel, virtio-gpu-pci | **valid**, 1280×800 | `valid-aarch64-kernel-console-1280x800.png` |
| Alpine x86_64 direct kernel, VGA | **valid**, 640×480 | `valid-x86-kernel-console-640x480.png` |
| Alpine aarch64 UEFI + ramfb + ISO | **valid**, 800×600, guest login | `valid-aarch64-uefi-ramfb-login-800x600.png` |
| Android-x86 4.4-r5 ISO, VGA | **valid**, 800×600, Android setup wizard | `android-x86-4.4-r5-setup-800x600.png` |
| Imported CWM/TWRP ZIP through `RecoveryZip.prepare` | **valid**, 640×480 | `valid-imported-recovery-zip-640x480.png`; `imported-recovery-provenance.json` |
| ARM32 virtio-gpu fixture after fbdev write/pan flush | **valid**, 1280×800, first frame ≈2.3 s | `scripts/fastboot-ci.sh` summary |
| 20 fresh aarch64 cold boots | **20/20 valid** | `cold-boots-20x-summary.json` |

The Android capture is the **setup wizard** ("Welcome", language list,
"Emergency call"), not a home screen. It proves the display path reaches a real
Android UI. It does **not** prove a phone-brand ROM reaches its own home screen.

The virtio-gpu fbdev path needed a kernel flush: it previously updated the
host only on fillrect/imageblit, so direct `/dev/fb0` writes and Android
gralloc frames stayed black. `scripts/patch-arm32-fbdev.py` now gives
`fb_write` and `fb_pan_display` full-scanout dirty callbacks.

## Acceptance status

| Requirement | Status | Notes |
| --- | --- | --- |
| Fail on QEMU placeholder | **PASS** | Negative job fails; old false positive reproduced |
| Show real guest pixels | **PASS** for the captured guests | Kernel console, UEFI login, Android setup, imported ZIP |
| 20 cold boots with a frame | **PASS** for the Alpine control | 20/20 valid; imported/phone-brand ROM not yet 20× |
| QMP capture with device/head enumeration and diagnostics | **PASS in probe**; app path added | QMP probe writes `qmp-diagnostics-{1,5,15,60,180}s.json`; iOS runner now enumerates `info qtree` devices and tries heads |
| Cold boot into a real guest with ANGLE renderer | **UNVERIFIED** | Needs an iOS device/simulator; this container has no Metal/ANGLE runtime |
| OEM/open Android fixture, phone-brand ROM reaches its own home screen | **UNVERIFIED** | Android-x86 is an open fixture but stops at setup; no Samsung/HTC/Motorola firmware was supplied or downloaded |

**Do not read this document as proof that a phone-brand full-system ROM boots to
its home screen.** That remains unverified. The setup wizard may be the ROM's
own first-boot state; bypassing it needs a separate, evidenced change.

## Reproduce

```bash
# One path at a time (Linux, QEMU, tesseract optional):
scripts/display-proof.sh control-aarch64
scripts/display-proof.sh control-x86
scripts/display-proof.sh negative
scripts/display-proof.sh cold-boots
scripts/display-proof.sh android
scripts/display-proof.sh uefi
scripts/display-proof.sh imported
```

`WORK_ROOT` and `AEMU_CACHE` control where frames and downloads are stored.
CI runs the same commands in `.github/workflows/display-proof.yml`, uploads the
frames/reports, and fails the `summary` job if any matrix leg fails. The
`negative` leg also reproduces the old `> 1000` non-black false positive.
