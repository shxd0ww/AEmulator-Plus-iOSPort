# AEmulator — iOS port (scaffold)

This repository starts the **iOS port** of
[AEmulator Plus](https://github.com/somerandomusernam2/AEmulator-Plus)
(`app.aemu.plus`, GPL-3.0), an Android app that boots Android firmware with a
patched QEMU engine.

> **Read this first:** an APK cannot be "converted" into an IPA. iOS and Android
> share no runtime, and the emulator core depends on Android kernel facilities
> (binder, ashmem, HALs, SurfaceFlinger). A port is a re-implementation, not a
> build step. Also, an installable `.ipa` can only be built on macOS with Xcode
> and an Apple signing identity — not in this Linux container.
>
> The full analysis, constraints (JIT, App Store, GPLv3), effort estimate and
> phased roadmap are in [`docs/PORT-TO-IOS.md`](docs/PORT-TO-IOS.md).

## What works here today

`ios/AEmulatorCore` is a real, Foundation-only Swift package, compiled and
unit-tested (27 tests):

- `.aetheme` theme model, validation and JSON codec
- the six presets: Original, Sunset, Gingerbread 2.x, Honeycomb 3.x, Holo 4.x,
  Lollipop 5.x
- ROM library: ordered list, drag-reorder, named folders, move-to-folder
- firmware format detection (ISO, ZIP, Odin tar.md5, factory tgz, system.img,
  OTA system.new.dat.br, SBF, sparse, EDL, PAC, NBH, RUU, raw NAND)
- renderer selection: **ANGLE (Metal)** or **ANGLE (OpenGL)**

`ios/AEmulatorApp` is a SwiftUI shell that exercises those pieces: a library
with folders and reorder, a theme editor with a live preview and `.aetheme`
import/export, and a settings screen with the renderer picker. It builds on
macOS/Xcode. The device build also links the in-process ARM engine
(`libaemu_ios.a`), but it does **not** boot Android yet; see
[`docs/ENGINE-STATUS.md`](docs/ENGINE-STATUS.md) for the exact verified scope.

## Layout

```
docs/PORT-TO-IOS.md          # the plan and the hard truths
ios/AEmulatorCore/           # Swift package (tests run anywhere, incl. Linux)
ios/AEmulatorApp/            # SwiftUI app shell
ios/AEmulatorAppTests/       # app-target smoke tests
ios/project.yml              # XcodeGen spec -> AEmulator.xcodeproj
.github/workflows/ios-build.yml
```

## Build

CI builds an installable **unsigned IPA** artifact on every push (sign it with
AltStore/SideStore/Sideloadly on install), and an optional **signed IPA** when
Apple credentials are configured. See [`docs/CI.md`](docs/CI.md).

Core package (any platform with Swift):

```sh
swift test --package-path ios/AEmulatorCore
```

iOS app (macOS only):

```sh
brew install xcodegen
cd ios && xcodegen generate
open AEmulator.xcodeproj
```

Signing and distribution require an Apple Developer account. See
[`docs/PORT-TO-IOS.md`](docs/PORT-TO-IOS.md) §5.

## License

GPL-3.0, inherited from upstream. Any distributed iOS build must ship
corresponding source. See §7 of the port plan.
