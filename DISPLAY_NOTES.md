# Display state notes

Measurement date: 2026-12-06. Host QEMU: 10.0.13 (Debian). Guest
evidence is under `docs/evidence/display/placeholder-state/`.

## Result by guest

### Alpine aarch64 control

- **Case 1, transient placeholder.** QMP returned QEMU's no-scanout
  placeholder at t+1s, t+2s, and t+3s.
- First placeholder: **1.0s**. Last placeholder: **3.0s**.
- First valid frame: **5.0s** (1280x800).
- Placeholder rejections: **3**. Placeholders after the first valid frame:
  **none**.
- Rejections stop when the guest scanout appears.
- Evidence:
  - `docs/evidence/display/placeholder-state/alpine-control-t001-placeholder.png`
  - `docs/evidence/display/placeholder-state/alpine-control-t005-first-valid.png`
  - `docs/evidence/display/placeholder-state/alpine-control-report.json`
  - `docs/evidence/display/placeholder-state/alpine-control-serial.log`

The serial log shows the Alpine kernel and initramfs starting; the
placeholder is therefore QEMU waiting for the guest to initialise virtio-gpu,
not a dead guest.

### Open AOSP fixture (Android-x86 4.4-r5 ISO)

- First valid frame: **1.0s**. No placeholder was observed.
- Valid frames at 1, 2, 3, 5, 8, and 15 seconds; the longer run also produced
  valid frames at 60, 120, and 180 seconds.
- The t+180s frame is the Android welcome screen, not a boot menu.
- Evidence:
  - `docs/evidence/display/placeholder-state/android-t001-first-valid.png`
  - `docs/evidence/display/placeholder-state/android-t180-setup.png`
  - `docs/evidence/display/placeholder-state/android-report.json`

### Imported CWM/TWRP ZIP path

This is the synthetic CWM/TWRP ZIP used by `imported-display-proof.sh`; it is
not a phone-brand ROM.

- First valid frame: **1.0s**. No placeholder was observed.
- Placeholder rejections: **0**.
- Evidence:
  - `docs/evidence/display/placeholder-state/imported-t001-first-valid.png`
  - `docs/evidence/display/placeholder-state/imported-report.json`
  - Provenance: `/tmp/aemu-display/imported/provenance.json` from the run.

### UEFI + ramfb control

- First valid frame: **60.0s**. No placeholder.
- Evidence: `docs/evidence/display/placeholder-state/uefi-report.json`.

## Cold-boot check

`display-proof.sh cold-boots` ran **20/20** Alpine aarch64 boots at t+10s.
Every run produced a valid frame; 0 runs contained a placeholder.
Summary: `docs/evidence/display/placeholder-state/cold-boots-summary.json`.

## Which component was missing?

For all measured guests a valid frame appeared, so no component was missing.
The persistent cases are classified by `DisplayFailureClassifier`:

- **(A) guest never created a scanout**: kernel serial present but no frame;
  fallback text names the guest driver/fbcon/`console=tty0` checks.
- **(B)/(C) wrong head/console or late surface**: QMP polls every graphic
  device and heads 0-3, and records the polled device/head in
  `qmp-diagnostics-*.json`.
- **(D) display device not attached**: QMP `info qtree` has no graphic device.
- **(E) guest drew then lost it**: a valid frame was recorded before timeout;
  the failure names the guest graphics stack and asks for logcat/SurfaceFlinger
  evidence.

## Polling and app display

- QMP `screendump` enumerates every device discovered from `info qtree`
  (`video0` and the default device) and heads 0, 1, 2, and 3.
- The first **valid** frame wins; a placeholder from the first device no longer
  masks a valid frame on another device/head.
- The app shows that same valid frame. QMP diagnostics record
  `polled_device`, `polled_head`, `poll_interval_seconds`, and
  `rejection_streak`.
- Polling starts at 250 ms, backs off to 500 ms, 1 s, then 2 s while rejected,
  and returns to 250 ms after a valid frame or a size change.

## State machine

`DisplaySessionTracker` emits exactly:

1. one `WAITING_FOR_GUEST_GRAPHICS` line when the listener starts;
2. one `FIRST_VALID_FRAME` line with elapsed seconds and rejection count;
3. one `GRAPHICS_FAILED` line only after the profile timeout.

It keeps first/last rejection time, first valid time, rejection count, valid
frame count, last verdict, and last frame size. The snapshot is written to
`display-session.json` in the session documents directory and shown in
Diagnostics.

## Acceptance checks

| # | Check | Status | Evidence |
|---|---|---|---|
| 1 | `DISPLAY_NOTES.md` states the case per guest with timestamps and PNGs | PASS | This file and `docs/evidence/display/placeholder-state/` |
| 2 | Alpine control: first valid time, rejections stop, 20/20 cold boots | PASS (local and CI) | 5.0s; last placeholder 3.0s; 20/20 summary; Display proof run [47600454570](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47600454570) |
| 3 | Normal boot log has no repeated rejection lines | PASS (unit) | `DisplaySessionTrackerTests`; 100 rejections produce one waiting and one first-valid entry, no error entries |
| 4 | Open AOSP fixture and imported-ROM path valid or diagnosed | PASS (local and CI, synthetic imported fixture) | Android t+1s and t+180s; imported t+1s; Display proof run [47600454570](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47600454570) |
| 5 | Waiting state and serial log visible in app UI | PASS (code) / UNVERIFIED (device) | `VmSessionView` waiting panel and `EngineLogView` |
| 6 | State-machine and detector tests pass in CI | PASS | 108 tests locally; iOS build run [47600963310](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47600963310) (Core tests + simulator app tests) |
| 7 | On-device iPhone waiting -> live frame with diagnostics bundle | UNVERIFIED | See checklist below |

## On-device checklist

1. Install the unsigned IPA with Sideloadly/AltStore.
2. Start the Alpine probe and confirm the UI reads
   `WAITING_FOR_GUEST_GRAPHICS`, shows the serial log, and then shows the live
   frame.
3. Confirm Diagnostics shows `display-session.json` counters: first rejection,
   last rejection, first valid, rejection count.
4. Start the Android ISO and imported ROM; record whether the UI reaches
   `RUNNING` or `GRAPHICS_FAILED`.
5. If `GRAPHICS_FAILED`, attach `serial.log`, `qemu-stderr.log`,
   `display-session.json`, `qmp-diagnostics-*.json`, and a screenshot.

## CI evidence

Final branch head `45212f9`:
- iOS build: [run 47601803007](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47601803007) passed.
- Display proof: [run 47601803010](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47601803010) passed.
- QEMU probe: [run 47601799117](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47601799117) passed.

The state-machine code was introduced in `1a0198d` and compiled in `e155d89`:

- Display proof: [run 47600454570](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47600454570)
  - control-aarch64, control-x86, cold-boots (20/20), android, imported, uefi, negative, summary all passed.
- iOS build: [run 47600963310](https://github.com/shxd0ww/AEmulator-Plus-iOSPort/actions/runs/47600963310)
  - unsigned IPA built; Core tests and simulator app tests passed.
  - IPA SHA-256: `dde28245e145d343b5b32079a5d62bd357b55ee77ad69a96a0ab9a7597b9084b`.
  - The binary contains `WAITING_FOR_GUEST_GRAPHICS`, `FIRST_VALID_FRAME`, and
    `GRAPHICS_FAILED`; the bundle still has the SeaBIOS ROM hashes from the
    previous display fix.

## Not verified

- Phone-brand imported ROM booting to its own home screen remains UNVERIFIED.
- The on-device UI and diagnostics attachment remain UNVERIFIED.
- No signed IPA is claimed here.
