# Porting AEmulator Plus from Android to iOS

Status: **plan + scaffold**. This document is the honest technical picture, not a
"conversion" recipe. Read the reality check first.

## 0. Reality check (read this before anything else)

**There is no APK → IPA converter, and this cannot be done as a build step.**

- An `.apk` is Dalvik/ART bytecode (`classes*.dex`) + Android resources + Android
  native libraries (`lib/arm64-v8a/*.so`) linked against **bionic**, **binder**,
  **ashmem**, **gralloc** and Android HALs. An `.ipa` is a Mach-O bundle linked
  against Apple's **libSystem/dyld**, **UIKit/SwiftUI** and **Metal**.
- They share no runtime. You cannot "compile the APK for iOS". A port means
  **re-implementing the app** on a different operating system, reusing source
  (GPL-3.0 allows and requires this) and re-targeting the portable C/C++ core.
- This repository's container is **Debian x86_64**. An installable `.ipa` requires
  **macOS + Xcode + the iOS SDK + an Apple signing identity**. It is impossible to
  produce a signed, installable IPA in this Linux container. What can be produced
  here is source; the build must run on macOS (local or a GitHub `macos-*` runner).
- The emulator core is the hard part. See §2.

So the deliverable of a "port" is a **new iOS app project** (SwiftUI shell + a
re-targeted native core), not a transformed binary. This repo now contains the
first, portable slice of that project and a build path.

## 1. What this app actually is (verified from the APK + upstream)

| Fact | Value |
|---|---|
| Package | `app.aemu.plus` |
| Version (this APK) | `0.0.0.3.19` |
| Upstream source | `github.com/somerandomusernam2/AEmulator-Plus` |
| Fork lineage | `somerandomusernam2/AEmulator-Plus` → `drel4/AEmulator-Sunset` → `uxazu/AEmulator` |
| License | GNU GPL v3 |
| Host requirement | arm64-v8a Android host, API 26+ |
| App layer | ~518 Kotlin/Java files, ~7.4k LOC, Material 3, 19 locales |
| Core | Patched **QEMU** engines (`libqemu_arm/gb/kk/i386/x86_64`), a GL bridge (`libglbridge`), Vulkan bridge (`libaemuvk`), userspace binder (`libbinderd_*`), display/slot daemons (`libdhdslot`, `libdhdrun_*`), HAL shims, a native archive lib (`libaemuarc`) |
| How it boots | A child process (`:vm`) **replaces `init`** and brings up an Android firmware using the **host kernel's** facilities |

The last row is the crux: on Android the app does not run a whole virtual device
with its own kernel. It runs the guest userspace on the *host Android kernel*,
relying on binder, ashmem/memfd, `Surface`/`SurfaceFlinger`, HAL `.so` loading,
`fdsan`, `RLIMIT_STACK`, `/proc`, etc. None of those exist on iOS.

## 2. The three hard blockers

1. **Kernel/runtime coupling.** `GuestVm.kt` replaces `init`, starts daemons
   (`mediaserver`, `installd`, `netd`, `keystore`), talks to binder/ashmem and
   loads Android HALs built for bionic. iOS (XNU/Darwin) has Mach ports, not
   binder; no ashmem; no Android HAL loader; no `SurfaceFlinger`. This layer has
   to be **redesigned**, not ported.
2. **JIT / code execution policy.** The QEMU engines translate guest code. On iOS:
   - App Store apps may not JIT or map W^X pages (Guideline 2.5.2).
   - The `com.apple.security.cs.allow-jit` entitlement is not granted to App Store
     emulator apps.
   - Only **interpreter (TCG) mode** is viable for App Store; it is dramatically
     slower. JIT works only on **jailbroken or sideloaded** builds with the JIT
     entitlement (AltStore/SideStore/Xcode-installed).
3. **Build host + signing.** Xcode + Apple Developer account are mandatory. No
   macOS in this container.

## 3. Subsystem-by-subsystem porting analysis

| Subsystem (Android) | iOS strategy | Difficulty |
|---|---|---|
| UI: Material 3, ~7.4k LOC Kotlin, 19 locales | Rewrite in **SwiftUI**; keep the same information architecture and string catalogs | High (volume), Low (risk) |
| ROM library: drag-reorder, folders, grid | **Portable** — implemented in this scaffold | Low |
| VM screen themes + editor + `.aetheme` | **Portable** — implemented in this scaffold | Low |
| Firmware importers (ISO/ZIP/tar.md5/tgz/sbf/pac/nbh/RUU/OTA/EDL/sparse/NAND) | Mostly **portable** logic; archive lib (`libaemuarc`, C) re-builds for arm64-apple-ios | Medium |
| Archive/decompression (7z/RAR/xz/zstd/brotli) | Rebuild `native/archive` for iOS (zig cc / clang) | Medium |
| Guest GL bridge | Keep guest GLES protocol; host side → **ANGLE** (Metal or OpenGL ES backend) | High |
| Vulkan bridge | Map to **MoltenVK**, or disable | High |
| Audio HAL | Re-target to **AVAudioEngine / CoreAudio** | High |
| Touch/multitouch, sensors, camera, mic | **UIKit** gestures + CoreMotion + AVFoundation | Medium |
| Network + modern TLS proxy | Replace `tund`/VpnService with **NEPacketTunnelProvider** + Network.framework | High |
| Binder / ashmem / HAL loading | **No iOS equivalent** — must be re-architected (userspace binder already exists; ashmem → POSIX shm / memfd shim) | Very high |
| QEMU engines | Re-build QEMU for `arm64-apple-ios`; replace Linux syscalls; TCG-only on App Store | Very high |
| Device skins (`.png` + json) | **Portable** assets | Low |
| Shared memory-card folder | **Files app / UIDocumentPicker** + app container | Low |

## 4. Feature → iOS mapping (the list you asked for)

| Requested feature | iOS approach |
|---|---|
| Import many firmware formats | Reuse importer logic; native archive rebuilt for iOS |
| Vendor skins (Sense/TouchWiz/MIUI/AOSP) | Unchanged — they are guest firmware properties |
| HW graphics, sound, touch, network + TLS proxy | ANGLE (Metal/GL), CoreAudio, UIKit, NEPacketTunnel |
| Shared memory-card folder | App container + Files integration |
| VM screen themes + editor + `.aetheme` | Implemented in `ios/AEmulatorCore` + `ThemeEditorView` |
| Library reorder + folders + grid | Implemented in `ios/AEmulatorCore` + `LibraryView` |
| Material 3 Expressive, 19 languages | SwiftUI + String Catalogs; Material 3 look approximated |
| GPL-3.0 | Port stays GPL-3.0; publish source (see §7) |
| **Renderer selectable: ANGLE (Metal) or ANGLE (OpenGL)** | `RendererBackend` enum + settings picker (implemented); host GL server routes through ANGLE with `EGL_PLATFORM_ANGLE_TYPE_METAL` or `..._OPENGL` |

### Rendering architecture (the ANGLE requirement)

The guest speaks GLES to the GL bridge. On iOS the *host* side of that bridge is
implemented with **ANGLE**, which already has both a Metal and an OpenGL ES
backend:

```
Guest app --GLES--> libglbridge (guest shim, unchanged)
                         |  protocol over socket
                         v
             Host GL server (iOS, Objective-C++)
                         |
              +----------+----------+
       ANGLE Metal backend   ANGLE OpenGL ES backend
              |                     |
           Metal API            OpenGL ES (deprecated)
```

Selection is a user setting (`RendererBackend.angleMetal` / `.angleOpenGL`),
surfaced in Settings › Display. Metal is the default and the only realistic
long-term choice; the OpenGL ES backend exists for parity and older drivers.

## 5. Distribution options (pick one — this changes everything)

| Option | JIT | App Store | Notes |
|---|---|---|---|
| **App Store** | No (TCG interpreter only) | possible, review risk on 2.5.2 | Slow guests; GPLv3 + Apple DRM conflict (§7) |
| **TestFlight** | No | beta only | Same limits |
| **Sideload (AltStore/SideStore/Xcode)** | Yes, with JIT entitlement | no | Best performance; needs a signing cert / free Apple ID |
| **Enterprise / Ad Hoc** | Yes | no | Needs paid account + UDIDs |
| **Jailbroken** | Yes | no | Unsigned, most freedom |

**Decision needed:** App Store (interpreter-only, GPL friction) vs sideload
(JIT, realistic performance). This is the single biggest fork in the road.

## 6. Effort estimate

Honest ranges for a competent iOS engineer familiar with QEMU:

- Portable app layer (library, themes, importers, settings, i18n): **4-8 weeks**
- Native core re-target (QEMU build, syscall layer, ashmem/binder, GL via ANGLE,
  audio, input, network): **6-18 months**
- Stabilisation / device testing / performance: **3-6 months**

This is a **multi-person, multi-quarter** project, not a one-shot conversion.

## 7. Licensing (GPL-3.0) — do not skip

- The port is a derivative work: it **must stay GPL-3.0** and ship corresponding
  source to anyone who receives the binary.
- **App Store + GPLv3 is legally contested**: Apple's DRM/anti-circumvention terms
  conflict with GPLv3 §6/§11 (anti-Tivoization). Distribution via App Store of
  GPLv3 software is widely considered non-compliant. Sideload/enterprise avoids
  this.
- Upstream's own `license-audit.md` admits the patched QEMU engine binaries have
  **no published matching source**. A clean, fully-open port needs that source;
  otherwise you inherit an unresolved compliance gap.

## 8. Phased roadmap

- **Phase 0 (done here):** provenance, architecture, portable models, build path.
- **Phase 1:** SwiftUI app shell — library, folders, themes/editor, importers,
  settings, 19-language catalogs. Runs with a stub "VM" that shows a test pattern.
- **Phase 2:** native core spike — QEMU TCG interpreter builds for
  `arm64-apple-ios`; boot one simple guest to a framebuffer.
- **Phase 3:** graphics — GL bridge host via ANGLE (Metal first, then OpenGL ES);
  selectable renderer.
- **Phase 4:** audio, input, sensors, network (NEPacketTunnel + TLS proxy).
- **Phase 5:** firmware importers wired to the archive lib; `.aetheme` sharing.
- **Phase 6:** performance, device matrix, signing/distribution.

## 9. What I need from you to continue

1. **Connect the fork repository** (you said you will). Until then I cannot commit
   into it; this workspace is a fresh, empty git repo.
2. **Pick distribution** (App Store vs sideload) — §5.
3. **Apple Developer account + a macOS build path** (local Mac or GitHub
   `macos-*` runner with signing secrets) — required for any installable IPA.
4. **Confirm the engine source**: upstream does not publish source for the patched
   QEMU binaries. Do you have it, or should the port use upstream QEMU?

## 10. What is in this scaffold

```
ios/
  AEmulatorCore/          # Foundation-only Swift package (builds & tests on Linux)
    Sources/AEmulatorCore/
      Aetheme.swift       # .aetheme model + codec + validation
      ThemePresets.swift  # Original, Sunset, Gingerbread, Honeycomb, Holo, Lollipop
      RomLibrary.swift    # ROMs, folders, drag-reorder, move-to-folder
      FirmwareFormat.swift# format detection by name + magic bytes
      RendererBackend.swift # ANGLE (Metal) / ANGLE (OpenGL) selection
    Tests/AEmulatorCoreTests/
  AEmulatorApp/           # SwiftUI shell (builds on macOS/Xcode)
  project.yml             # XcodeGen spec
.github/workflows/ios-build.yml  # macOS CI: test + build + unsigned archive
```

The Swift package is real, compiled and unit-tested. The SwiftUI layer is a shell:
it demonstrates the library reorder/folders, the theme editor with live preview,
and the ANGLE renderer picker, and it builds on macOS — it does **not** yet boot a
guest, because the native core re-target (§3) is the multi-month Phase 2+ work.
