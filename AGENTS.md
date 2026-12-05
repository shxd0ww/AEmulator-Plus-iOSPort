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
