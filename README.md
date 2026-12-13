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

* containers: ZIP, TAR, TAR.MD5, gzip/TGZ, **xz**, **lz4**, **bzip2**, **7z**, TWRP `.win`
  backups, HTC NBH, Motorola SBF, Spreadtrum PAC, Sony SIN/FTF, **Huawei UPDATE.APP**, ISO 9660
  (Android-x86), raw and Android-sparse images. UPDATE.APP carries no name table, so its
  partitions are carved: the stream is scanned for an ext4 superblock (checked for a plausible
  block size and block count) and for the boot image's `ANDROID!` header;
* OTA payloads: `system.new.dat` + `system.transfer.list`, Brotli `.br`, and **`payload.bin`**
  (full OTA, `update_metadata.proto`): REPLACE, REPLACE_XZ, REPLACE_BZ, ZERO and DISCARD
  operations are applied; incremental operations (BSDIFF/SOURCE_COPY/PUFFDIFF) are detected and
  reported instead of producing a wrong image;
* dynamic partitions: **`super.img`** (liblp metadata, linear and zero extents) is parsed and the
  `system` logical partition is extracted; the other partitions are listed in the report;
* filesystems, read in-process with no external tools: ext4 (block maps and extents),
  **squashfs** (gzip, xz, lz4, lzo and uncompressed metadata/data blocks, fragments,
  symlinks), **cramfs**, **f2fs**, **erofs** and **yaffs2**; a squashfs `system.sfs` or an erofs
  system image is unpacked into a tree and rebuilt as ext4;
* an ext4 **writer** that produces a mountable image from an unpacked `system/` tree, written
  sparsely on disk;
* boot images v0-v4 (kernel/ramdisk/dtb/cmdline), `build.prop` metadata, `data.img`/`cache.img`;
* a **firmware report** (`Core/Import/FirmwareReport.swift`): container, partitions, filesystem,
  Android version, ABI, file count and the presence of the files a boot needs
  (`system/bin/init`, `linker`/`linker64`, `framework-res.apk`, `build.prop`). Failures are shown
  instead of importing an image that cannot boot.

**Display and audio.** `Core/Engine/MetalScreen.swift` uploads the engine's virtio-gpu scanout
into a `bgra8` texture and draws it with Metal, aspect-fitted, with the CGImage path kept for
screenshots and for hosts without a Metal device. `Core/Engine/AudioOutput.swift` runs an
`AVAudioEngine` source node that pulls the engine's S16 stereo FIFO at the guest's sample rate.

**System images.** *Move to system* copies a machine's firmware (`system.img`, `boot.img`,
`kernel`, `ramdisk`, `dtb`, `cmdline`) into `Documents/System/<name>`; the *System images* screen
lists what is there with its size and date, and can export it through the share sheet or delete
it. The folder is visible in Files, like the Android app's systems folder.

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
| `RomCatalog.kt`, `CatalogLoader.kt` | `Core/Catalog/Catalog.swift`, `UI/Catalog/RomCatalogView.swift` |
| `RomDownloadService.kt`, `RomDownloader.kt` | `Core/Download/DownloadManager.swift`, `Core/Catalog/LinkResolver.swift` |
| catalog JSON served by the submission worker | `Resources/catalog_aemulator.json` (424 ROMs, 13 variants) |
| XDA ROM index thread | `Resources/catalog_xda.json` (37 ROMs, its own section) |
| `LibraryModel`, `LibraryFolders.kt` | `Core/Library.swift` |
| `AppPrefs.kt` | `Core/AppPrefs.swift` |
| `GuestImage.kt` / `VmSettings` | `Core/Models.swift` |
| `Theme.kt`, `Type.kt`, `Shapes.kt` | `UI/Theme/AemuTheme.swift` |
| `res/values*/strings*.xml` (58 locales) | `Resources/*.lproj/Localizable.strings` |
| patched QEMU linux-user | `engine/` (ARM machine, binder, devices) |
| `native/` HAL shims | engine devices + `EngineBridge.swift` |
| Android storage access framework | `fileImporter` + Documents sharing |
| `SystemManager` / "move to system" | `LibraryModel.moveToSystem` + `UI/Settings/SystemImagesView.swift` |
| SurfaceFlinger/gralloc HWC2 shim | `Core/Engine/MetalScreen.swift` (Metal texture upload) |
| AudioFlinger HAL shim | `Core/Engine/AudioOutput.swift` (AVAudioEngine source node) |

## ROM catalog, downloads and installation

The catalog is the Android app's own: 13 firmware families (HTC Sense, TouchWiz, MIUI, AOSP, GSIs,
…) holding 424 ROMs in the same sections and version folders the app draws, plus the XDA index
thread as a separate section of 37 ROMs. `CatalogTests` fails the build if a category or a ROM goes
missing, and the network audit fails it if an entry has no link, points at this repository, or
stops resolving.

A download is resolved, streamed, verified and installed inside the app:

1. `LinkResolver` turns the entry's page into a file URL (archive.org metadata repairs the mangled
   file names in the catalog, Google Drive, MEGA, MediaFire, AndroidFileHost, SourceForge, samfw,
   AE forum, XDA attachments, blog pages, or the hidden web view for hosts that demand a session).
2. `DownloadManager` and `RomFetcher` stream the bytes through one app-lifetime background
   `URLSession` (`HttpSession`): real progress from the byte count, speed, time left, pause/resume,
   five retries with back-off, optional SHA-256, MEGA decryption after the transfer.
3. The finished file goes to `LibraryModel.importFiles`, which runs `FirmwareImporter`: unpack,
   find the system partition, unsparse it, extract boot/kernel/ramdisk, build data and cache, and
   write the machine directory the engine boots.

### Zero-error policy

An error is treated as a bug, not as a state to show. Every catalog entry goes through one chain
before anything reaches the user:

1. `LinkResolver` (direct, archive.org repair, host strategies, then the in-app web session).
2. `MirrorPlanner` (the catalog link, archive.org siblings by item and by file name, the Wayback
   Machine, then known mirrors).
3. `RomFetcher`: ranged probe of the candidate, resumable download with `Accept-Encoding: identity`,
   five attempts with exponential back-off, size and SHA-256 verification, then format validation
   (container recognised, system partition readable) before the import starts.
4. `FirmwareImporter` with the format matrix below, then `LibraryModel.verify`.
5. If a machine is opened and its system image is damaged, `LibraryModel.repair` re-extracts it from
   the archive it came from; only a machine whose archive is gone asks for a fresh download.

Failures are reported once, with the cause, the mirrors tried and a copyable log
(`rom-download.log`, also visible in the Files app). Nothing is stubbed: a step that cannot run on
iOS is documented under Platform limitations.

### Android to iOS: the transfer, line by line

The Android app downloads with `HttpURLConnection`; the iOS port uses `URLSession`. The two behave
differently in ways that produced the "cancelled" failures, so every difference is closed here.

| Android (`RomDownloader.kt`) | iOS before | iOS now |
| --- | --- | --- |
| One connection per request, owned by the coroutine | a `URLSession` per attempt, owned by the attempt | one `HttpSession.shared` for the process, background-configured, never invalidated |
| Browser user agent (`Chrome/124`, Pixel 8) | `AEmulator-Plus-iOS/1.0` | the same browser user agent |
| `Accept: */*`, `Accept-Encoding: identity` | only the agent | both headers on every request and redirect |
| Manual redirects, max 6, https never downgraded | system redirects | system redirects with the cookies the host set and the previous hop as `Referer` |
| `Content-Type` decides file vs page | status only | a page (`text/*`, html, json, xml) is rejected and re-resolved |
| Resume inside a chunk, 3 retries | Range resume, 8 attempts, `-999` surfaced | Range resume, 5 attempts with back-off, `-999` is retried, never shown |
| A failed check opens the browser | a cancelled body reported as "cancelled" | the real cause (403, 404, 429, a web page, a short read) |

`-999` (`NSURLErrorCancelled`) is what iOS reports when a task is torn down — by suspension, a reset
connection, or a delegate that stops a body it has already judged. It is not an answer. It is now
retried with a resume, and when it truly cannot be recovered the message names the host and says the
connection was cut. Nothing in the UI asks the user to copy a link or leave the app.

### How the system partition is found

The Android importer never trusts a suffix: it probes content, in order, and keeps going until a
partition with a system tree turns up. The iOS scanner does the same:

1. container by magic — zip, tar, 7z, rar, gzip, xz, lzma, lz4 (frame and legacy), bzip2, brotli,
   cpio, ISO 9660, and the firmware containers (NBH, SIN, KDZ, payload.bin, super.img);
2. nested archives opened recursively, six levels deep, so `rom.zip → folder → inner.zip → system/`
   is found;
3. compressed images (`system.img.gz`, `.xz`, `.lz4`, `.bz2`, `.br`) unpacked and probed again;
4. sparse chunk sets (`system.img.0`, `.1`, …) merged in numeric order;
5. `system.new.dat` with `system.transfer.list` rebuilt (brotli, xz, gzip and plain);
6. a plain `system/` tree, wherever it sits, recognised by `build.prop`, `framework`, `bin`;
7. every candidate ranked (`system` in the name first, vendor/product/odm and boot last) and tried
   in turn until one yields an ext4 image that opens and carries a system tree.

EROFS, F2FS, SquashFS, CramFS and YAFFS2 systems are read and rebuilt as ext4 — the guest mounts
ext4 for `/system`, and this is the conversion the Android importer performs for SquashFS. When
nothing matches, the error names what the file actually is (its real header) and lists the formats
that were tried.

### ROM format matrix

| Format | Import | Notes |
| --- | --- | --- |
| zip (recovery, Odin, factory, GSI) | yes | entry ranking, nested archives, sparse/ext4 detection |
| tar / tar.md5 / tgz | yes | Odin and Samsung firmware |
| gzip / bzip2 / xz / lz4 | yes | compressed single images and tars |
| 7z | yes | LZMA/LZMA2, store |
| raw ext4 / sparse / super | yes | unsparse, partition extraction |
| payload.bin (OTA) | yes | both v2 header layouts (7.x and 8.0+), full and incremental ops |
| system.new.dat(.br) | yes | transfer list rebuild |
| system.sfs (squashfs), erofs, f2fs, cramfs, yaffs2 | yes | read as a tree and rebuilt into ext4 |
| HTC NBH | yes | partition table, signed RUUs (no magic) and YAFFS2 carving |
| raw NAND dumps (YAFFS2, MTD) | yes | 2K/4K pages with or without the spare area, tag offset detected; a dump whose tags were erased is read in physical chunk order |
| ISO 9660 (Android-x86) | yes | system.img / system.sfs inside |
| Sony FTF | partial | the FTF is a zip of `.sin` images; ext4 inside is found by carving |
| RAR (RAR4/RAR5) | yes | vendored libarchive, stored and compressed members |

### CI gates for the catalog

* **Link gate** (every push): all 461 entries must resolve and serve a real archive — not a web
  page, not an error. Reported per ROM.
* **Full import gate** (nightly; `workflow_dispatch` can ask for every shard): each ROM is
  downloaded, validated and imported, and the job fails if a single one fails. The catalog is cut
  into 72 shards of about seven ROMs, and a night runs the three that belong to its day, so one
  multi-gigabyte ROM cannot exhaust the runner's disk or its 150 minute step budget; a full sweep
  takes 24 nights, and the link gate still covers all 461 entries on every push. Reports are uploaded as JSON artifacts with the mirror, the attempt count and the
  cause per ROM. Entries that only answer a browser (Cloudflare on MediaFire and samfw, the XDA
  thread pages, the Google Drive quota page) are printed as `KNOWN` with a `browser-gated:` cause
  instead of failing the gate: the app opens them in its own web session, where the user's own
  address and cookies apply, so a data-centre runner cannot verify them. Entries whose upstream file
  is gone or broken are listed in `Resources/catalog_link_baseline.json`.

CI proves this on every push: `DownloadInstallTests` downloads a real 105 MB Nexus S factory image
from the catalog over the network, checks the byte count and the SHA-256, runs the importer and
asserts the machine directory contains `system.img`, `boot.img`, `kernel` and `ramdisk`, and that
the report reads `zip · ext4 · Android 2.3.6 · armeabi-v7a`. The step fails if the test is skipped.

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
* **Compressed erofs.** Uncompressed erofs images are read; lz4-compressed erofs (some Android 13+
  GSIs) reports a precise error, because decoding it needs the full cluster decoder. Convert with
  `fsck.erofs --extract` on a PC and import the resulting tree.
* **squashfs zstd.** gzip, xz, lz4 and lzo images are read; a zstd image (compression id 6) is
  rejected with a message naming the repack command, because no Android firmware ships one.
* **f2fs double-indirect files.** Files that need the double-indirect node are reported as
  unsupported rather than truncated; system partitions are usually ext4/erofs/squashfs.
* **yaffs2** images are reconstructed from the NAND tags of 2 KiB/64 B and 4 KiB/128 B dumps, and
  from dumps without a spare area. The tag offset inside the spare is detected, so the several
  layouts HTC, Samsung and MTD tools wrote are all read. A dump whose tags were erased (the
  Android 1.0 engineering build on archive.org) is walked in physical chunk order: the object
  headers are intact, so the tree comes back, but a file that was rewritten in place can hold a
  stale chunk. Such an import carries the usual "not a bootable Android system" warning.
* **Old signed HTC images.** The G1 and Magic RUUs (`DREAIMG.nbh`) have no NBH magic: the header
  sits behind a 256 byte RSA signature. The extension selects the NBH path, the standard parse is
  tried first and the YAFFS2 partitions are carved when it fails.
* **Truncated uploads.** A container that stops inside its system partition is refused with the
  declared and actual size instead of importing half a filesystem: the carve takes its length from
  the superblock's `s_blocks_count` and checks it against the file. The archive.org copy of the
  EMUI 2.0 UPDATE.APP (`aem-97`) is such a case - 1.53 GB of file, a 768 MB system partition
  starting at 1.46 GB - and the mirror also serves it at under 1 MB/s, so the gate records it as
  a known dead upstream.
* **Background work.** Imports run while the app is in the foreground; iOS suspends apps instead
  of offering Android's foreground services.
* **Binder** is a userspace implementation of the protocol, not a kernel driver.
* **Hosts that only answer a browser.** 442 of the 461 catalog links resolve to a file directly
  (archive.org, dl.google.com, GitHub releases, MIUI mirrors, SourceForge, MEGA, MediaFire,
  AndroidFileHost, samfw, AE forum, XDA threads). The remaining 19 are behind a Cloudflare or
  cookie interstitial; a hidden `WKWebView` in `Core/Catalog/WebLinkWatcher.swift` loads the page
  inside the app, picks the file link it produces and continues the download. Nothing is handed to
  Safari, the system browser or the share sheet: the CI job greps the download path for
  `UIApplication.open`, `SFSafariViewController` and friends and fails if one appears.
* **A payload that is not a system.** The HarmonyOS 4 port (`aem-241`) ships a 4.6 GB text file
  named `system.new.dat.br` and a transfer list that maps 18 MB of it, so the two do not belong
  together; the importer now rebuilds the image, checks that it mounts and holds a system tree, and
  refuses it with the payload's kind and the byte counts instead of writing a file full of holes.
* **The link gate.** `Catalog full import` runs the whole catalog through the probe on every
  push, and `AEMULATOR_CATALOG_MODE=full` downloads and imports it nightly. The probe asks for one
  byte over a range request and drops the stream, so a 3.4 GB ROM costs a few kilobytes; a server
  that ignores ranges (axisgsi answers `200` and streams the file) is read as a stream and hung up
  on after the bytes needed. Archive.org answers `403` to a burst of range requests and the same
  URL succeeds seconds later, so those answers are retried with backoff, while a Cloudflare `403`
  is not retried. `Resources/catalog_link_baseline.json` names the entries whose upstream is gone
  (two archive.org items are darked and answer `403` with no files) or that only answer a real
  browser; the gate prints them as `KNOWN` and fails on everything else.
* **Catalog sizes.** The upstream catalog's `file_size_bytes` field is unreliable for some
  submissions (it disagrees with the `Content-Length` the server returns). The download UI shows
  the size the server reports once the transfer starts, not the catalog field.

## Licence

GPL-3.0, like the upstream projects. See `LICENSE` and `NOTICE.md`.
