# AEmulator Plus for iOS

A native iPhone/iPad port of [AEmulator Plus](https://github.com/somerandomusernam2/AEmulator-Plus)
(GPL-3.0), the Android app that boots real Android system images with no root and no PC.
It builds into an unsigned `.ipa` in CI; no signing secrets are involved.

## What is here

| Path | What it is |
| --- | --- |
| `ios/AEmulatorPlus` | The app: SwiftUI port of the Material 3 UI, the firmware importer, the library, the VM screen and settings |
| `ios/AEmulatorPlusTests` | Unit tests: ext4 builder/reader, ZIP/TAR/sparse/OTA parsing, boot images, models, catalog, interpreter |
| `ios/AEmulatorPlusUITests` | Smoke test that launches the app and checks the library, settings and help screens render |
| `engine` | Emulation engine in C: ARMv7 interpreter, MMU, GIC, timer, PL011, virtio-net + user-mode NAT, binder, audio, display |
| `engine/third_party/brotli` | Vendored Brotli reference decoder (OTA `system.new.dat.br`) |
| `scripts/gen_strings.py` | Generates the 58 `.lproj/Localizable.strings` files from the Android `res/values*/strings*.xml` resources |
| `.github/workflows/ios.yml` | Builds the engine, runs the tests, builds the app and packages the unsigned `.ipa` |

## Architecture

**UI.** SwiftUI reimplementation of the Compose screens using the Android source's colours,
shapes, type scale and strings. `UI/Theme/AemuTheme.swift` holds the Material 3 palette
(`Theme.kt`), the dynamic-colour seed scheme, the Roboto type scale and the shape tokens.
`UI/Components/M3.swift` holds cards, buttons, switches, chips, segmented buttons, dialogs,
sheets, snackbar and progress bar. Visible strings come from the generated `.lproj` files
(58 languages, Android `%1$s` formats converted to `%1$@`); the language is switched at runtime
like `AppPrefs.wrap()`.

**Importer.** `Core/Import` is a real firmware pipeline, not a stub:

* containers: ZIP, TAR, TAR.MD5, gzip/TGZ, TWRP `.win` backups, HTC NBH, Motorola SBF,
  Spreadtrum PAC, Sony SIN/FTF, ISO 9660 (Android-x86), raw and Android-sparse images;
* OTA payloads: `system.new.dat` + `system.transfer.list`, Brotli `.br`;
* partitions: ext4 reader (block maps and extents) and an ext4 **writer** that produces a
  mountable image from an unpacked `system/` tree, written sparsely on disk;
* boot images v0-v4 (kernel/ramdisk/dtb/cmdline), `build.prop` metadata, `data.img`/`cache.img`.

**Engine.** The Android app ships a patched QEMU 8.2.4 linux-user binary: guest programs call
Linux syscalls on the Android kernel and the patch set adds the binder driver, framebuffer, TLS
and identity bridges. iOS has no `fork/exec`, no `/dev/binder`, no writable syscall surface, so
that binary cannot run. The port keeps the guest-facing contracts and replaces the host interface:

* a full-system ARM machine with two software cores, neither of which needs a JIT:
  ARMv7-A (`engine/src/aemu_cpu.c`: ARM/Thumb/Thumb-2, short-descriptor MMU with TLB, banked
  registers, exception vectors, CP15) and AArch64 (`engine/src/aemu_cpu64.c`: A64 data
  processing, loads and stores, branches, system registers, exceptions). Instruction translation
  happens in software, so a stock device with no writable-execute memory boots the same firmware
  as a side-loaded build;
* devices: PL011 console (the log), GIC, generic timer, linear framebuffer, virtio-gpu 2D scanout
  (uploaded to a Metal layer by the host), input ring, audio FIFO, virtio-mmio network device with
  DHCP/ARP/ICMP/DNS/TCP NAT (`aemu_net.c`);
* binder in userspace (`aemu_binder.c`): nodes, refcounts, context manager, transactions and
  replies, death notifications, the same `BC_*`/`BR_*` semantics;
* the boot chain (`aemu_vm.c`) runs the firmware's own kernel first (ATAGS or the supplied DTB).
  If that kernel faults, stage B retries with `generic-kernel.img` from the machine folder (a
  kernel for the same Android release and architecture), and stage C runs the image patched at
  import time. The stage that failed, the number of attempts and the real reason are reported in
  `AemuBootReport` and in the in-app log;
* guest code pages are decoded once and cached in `bootcache/` (`aemu_cache.c`), which is why the
  second boot of a machine is faster than the first, as in the Android app.

`engine/tests` boots two freestanding images (ARMv7 and arm64) with the JIT off, checks the
launcher reaches the guest mailbox and captures the 540x960 screen to PNG.

## Android to iOS map

| Android | iOS |
| --- | --- |
| `MainActivity` + `Home.kt` | `UI/Home/LibraryView.swift` |
| `VmActivity` + Sunset controls | `UI/VM/VmView.swift` |
| `SettingsSheet.kt` | `UI/Settings/SettingsSheet.swift` (`VmSettingsEditor`) |
| `AppSettings.kt` | `UI/Settings/SettingsSheet.swift` (`AppSettingsView`) |
| `RomCatalog.kt`, `CatalogLoader.kt` | `UI/Catalog/RomCatalogView.swift` |
| `LibraryModel`, `LibraryFolders.kt` | `Core/Library.swift` |
| `AppPrefs.kt` | `Core/AppPrefs.swift` |
| `GuestImage.kt` / `VmSettings` | `Core/Models.swift` |
| `Theme.kt`, `Type.kt`, `Shapes.kt` | `UI/Theme/AemuTheme.swift` |
| `res/values*/strings*.xml` (58 locales) | `Resources/*.lproj/Localizable.strings` |
| patched QEMU linux-user | `engine/` (ARM machine, binder, devices) |
| `native/` HAL shims | engine devices + `EngineBridge.swift` |
| Android storage access framework | `fileImporter` + Documents sharing |

## Build

Requires Xcode 16, XcodeGen 2.42.0 and iOS 16 or newer.

```sh
make -C engine test          # engine unit tests on the build machine
make -C engine boot          # headless armv7 + arm64 boot test (needs zig, screenshots in build/boot)
make -C engine ios sim       # device and simulator archives of the engine
cd ios && xcodegen generate
xcodebuild test -project AEmulatorPlus.xcodeproj -scheme AEmulatorPlus \
  -destination "platform=iOS Simulator,name=iPhone 16"
xcodebuild -project AEmulatorPlus.xcodeproj -scheme AEmulatorPlus \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO build
```

CI does all of the above on a macOS runner, runs the unit and UI tests on a simulator, packages
`Payload/AEmulatorPlus.app` into `AEmulatorPlus.ipa` and uploads it as
`AEmulatorPlus-unsigned-ipa`.

## Platform limitations (documented, not hidden)

* **No linux-user engine.** iOS cannot run the patched QEMU user-mode binary. The port runs the
  firmware's kernel on its own ARM machine. 32-bit Android kernels execute; the guest reaches the
  point where its drivers ask for hardware the machine does not provide, and the log says so.
* **arm64 firmware** runs on the A64 interpreter core, so no debugger or JIT entitlement is
  needed. Speed is interpreter-class: a 64-bit firmware boots, but it is not as fast as QEMU TCG
  with a JIT.
* **No JIT is required.** App Store builds have no writable-execute memory; both cores translate
  in software, so the JIT setting only selects the optional faster path on builds that have it.
* **Unmodelled hardware.** Vendor kernels that need a specific GPU, camera or modem block early;
  the boot chain falls back to the generic kernel and the log names the missing device.
* **Squashfs** (`system.sfs`) is not unpacked on-device; convert it to `system.img` first.
* **Background work.** Imports run while the app is in the foreground; iOS suspends apps instead
  of offering Android's foreground services.
* **Binder** is a userspace implementation of the protocol, not a kernel driver.
* **Catalog downloads** use `URLSession`; very large ROMs should be downloaded in Files and
  imported from there.

## Licence

GPL-3.0, like the upstream projects. See `LICENSE` and `NOTICE.md`.
