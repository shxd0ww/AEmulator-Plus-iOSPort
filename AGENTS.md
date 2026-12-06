# AGENTS.md

## What this repo is

iOS port of AEmulator Plus (`app.aemu.plus`, GPL-3.0), an Android app that boots
Android firmware with a patched QEMU engine. Upstream:
`https://github.com/somerandomusernam2/AEmulator-Plus` (fork chain:
AEmulator-Plus -> drel4/AEmulator-Sunset -> uxazu/AEmulator).

**An APK cannot be converted to an IPA.** The port is a re-implementation. Read
`docs/PORT-TO-IOS.md` before proposing engine work.

## Layout

- `docs/PORT-TO-IOS.md` — feasibility, constraints, roadmap, decisions.
- `ios/AEmulatorCore/` — Foundation-only Swift package (portable logic, tested).
- `ios/AEmulatorApp/` — SwiftUI shell (macOS/Xcode only).
- `ios/project.yml` — XcodeGen spec.

## Build / test

Core package (works on Linux):

```sh
swift test --package-path ios/AEmulatorCore
```

SwiftUI app (macOS only):

```sh
brew install xcodegen && cd ios && xcodegen generate
xcodebuild -project AEmulator.xcodeproj -scheme AEmulator \
  -destination 'platform=iOS Simulator,name=iPhone 15' CODE_SIGNING_ALLOWED=NO test
```

## Constraints to keep in mind

- Signed/installable IPAs require macOS + Xcode + Apple signing; not this container.
- App Store forbids JIT; QEMU is interpreter-only there. Sideload enables JIT.
- The native core depends on Android kernel facilities (binder, ashmem, HALs);
  these have no iOS equivalent and must be re-architected.
- Renderer is user-selectable: ANGLE (Metal) or ANGLE (OpenGL). Metal is default.
- Stay GPL-3.0; publish corresponding source for any distributed build.

## Display proof (do not trust non-black pixel counts)

QEMU's placeholder surface ("Guest has not initialized the display (yet).") has
more than 1000 non-black pixels, so the old `nonblack > 1000` gate reported
success without a guest frame. Use the classifier-backed probe instead:

```sh
scripts/display-proof.sh negative       # must fail the run
scripts/display-proof.sh control-x86    # must produce a valid frame
scripts/display-proof.sh android        # Android-x86 setup screen, not home
```

Evidence and the honest acceptance table are in `docs/DISPLAY-PROOF.md` and
`docs/evidence/display/`. Android-x86 reaches its setup wizard; a phone-brand
ROM reaching its own home screen remains unverified.

## Generic ARM32 imported-ROM path

- Build the kernel and Alpine probe with `scripts/build-arm32-virt-kernel.sh`.
  It uses the AOSP `android12-5.10-lts` source, `multi_v7_defconfig`, and
  `compat/kernel-configs/arm32-5.10.config`.
- The imported ZIP path is: `RecoveryZip.prepare` extracts the vendor init and
  converts `system/` to `system.img`; `GenericBootRamdisk` combines the vendor
  init with `aemu-init`; QEMU boots `vmlinuz-arm32` (never the vendor kernel).
- `aemu-init` mounts the ext4 system image, creates Android IDs and `/data`,
  `/cache`, `/dev/socket`, then execs the vendor init.
- Keep `ios/AEmulatorApp/Resources/boot/init.rc` free of `mkdir`/`chown`/
  `mount` commands. Old vendor init binaries crash while parsing those; the
  C init does that work before exec instead.
- Current evidence: `docs/evidence/display/REPORT.md`. Alpine ARM32 scanout is
  proven. A Novara 2.3 ROM reaches `aemu-init: stage=exec-android-init` and
  starts its services, but vendor services SIGSEGV on 5.10; home screen is not
  yet verified.
