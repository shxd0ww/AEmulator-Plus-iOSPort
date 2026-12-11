# CI: IPA build and real-ROM matrix

Two workflows matter:

| Workflow | Purpose |
|---|---|
| `.github/workflows/ios-build.yml` | Swift tests, ARM32 kernel, unsigned IPA for sideloading |
| `.github/workflows/rom-matrix.yml` | Boots real ROMs from `ci/roms.manifest.json`, captures frames, gates results |

There is no skip path. A missing ROM, download error, checksum mismatch,
missing credential, timeout or missing result is a failed job. The final
`gate-integrity` job fails if any boot job was skipped or cancelled, or if the
number of unique results is smaller than the manifest plan.

## 1. Matrix modes

| Event | Mode | Runner |
|---|---|---|
| every push / pull request / nightly / dispatch | `all`: every manifest ROM, sharded 12 ways per category | self-hosted `[self-hosted, aemu-roms]` |

`scripts/rom_matrix.py plan` produces the shard list. The boot jobs only fetch
the ROMs in their own shard. `gate` merges the result JSONs and fails on a
regression or on an unsupported ROM that unexpectedly starts booting.

## 2. Manifest and ROM sources

`ci/roms.manifest.json` has one entry per catalog ROM plus the Novara and CM7
regression ROMs. Only names, categories, source descriptors, hashes and sizes
are committed. No ROM, ZIP, image or Git LFS object is committed, and no ROM is
uploaded as a workflow artifact.

A source is one of:

```json
{"type": "public", "url": "https://example.invalid/rom.zip", "compression": "zstd"}
{"type": "store", "key": "roms/example.tar.zst", "compression": "zstd"}
{"type": "local", "path": "/opt/aemu-roms/example.zip"}
```

- `public`: direct HTTP(S), no credentials in the URL.
- `store`: S3-compatible bucket (Cloudflare R2 or Backblaze B2). Secrets:
  `ROM_STORE_ENDPOINT`, `ROM_STORE_BUCKET`, `ROM_STORE_KEY_ID`,
  `ROM_STORE_SECRET`.
- `local`: a persistent path on the self-hosted runner, default
  `/opt/aemu-roms/<id>`.

`scripts/fetch-rom.sh` (wrapper for `scripts/fetch_rom.py`) resolves the source,
verifies the manifest sha256 and size, keeps a sha256-keyed cache, decompresses
zstd/gzip/xz/lz4 and extracts 7z on the fly, copies only the decompressed ROM
to the work directory and deletes that copy after the boot. It never prints the
URL or secrets. Install `zstd`, `xz-utils`, `lz4` and `p7zip-full` on the runner.

Populate hashes from an artifact you actually verified:

```sh
scripts/update-rom-manifest.py --id <id> --file /path/to/verified-artifact
scripts/update-rom-manifest.py --scan-root /opt/aemu-roms
```

`scripts/validate-rom-manifest.py --mode all` is fail-closed: every entry needs
a 64-hex sha256 and a positive size. A missing hash is a red manifest job, not a
green skip. The smoke subset can be checked while the nightly set is being
backfilled with `--mode smoke`.

## 3. Store preparation

From a local folder of ROMs:

```sh
export ROM_STORE_ENDPOINT=https://<account>.r2.cloudflarestorage.com
export ROM_STORE_BUCKET=aemu-roms
export ROM_STORE_KEY_ID=...
export ROM_STORE_SECRET=...
scripts/prepare-rom-store.sh /srv/roms htc roms
```

The script extracts only `system*.img`, `vendor.img`, `boot.img`,
`recovery.img`, `super.img` and `system.new.dat`/`transfer.list` from ZIPs and
tars, falls back to the whole container when none are present, compresses with
`zstd -19`, computes sha256/size, uploads to
`s3://$ROM_STORE_BUCKET/roms/<id>.tar.zst`, and prints manifest JSON lines.

## 4. Self-hosted runner

Register a Linux runner with both labels:

```sh
./config.sh --url https://github.com/shxd0ww/AEmulator-Plus-iOSPort \
  --token <runner-token> --labels self-hosted,aemu-roms --name aemu-roms-1
```

Install `qemu-system-arm`, `qemu-system-x86`, `qemu-utils`, `zstd`,
`python3-pil`, `tesseract-ocr`, `awscli`, `unzip`, `swift` and a checkout of
the ARM32 kernel. Keep `/opt/aemu-roms` on a large local disk. The cache is
`~/.cache/aemu-roms` (or `AEMU_ROM_CACHE`), so it survives between jobs.

The hosted `ubuntu-latest` steps remain in the workflow as a fallback only for
small local smoke runs of `scripts/rom_matrix.py`. CI itself always uses the
self-hosted `aemu-roms` label, because the full manifest needs the local ROM
store and more disk than a hosted runner provides.

## 5. Storage budget

Known artifact bytes in the current manifest total about 101 GB. Many catalog
entries still have no size, so budget at least 250 GB for the decompressed
nightly cache plus 2x headroom for a shard that is decompressing while another
ROM boots. Per-category known totals:

| Category | Entries | Known bytes | Unknown sizes |
|---|---:|---:|---:|
| aosp | 111 | 19.34 GB | 68 |
| coloros | 6 | 0.00 GB | 5 |
| harmony | 5 | 3.98 GB | 3 |
| htc | 8 | 1.25 GB | 3 |
| lineage | 36 | 15.92 GB | 18 |
| miui | 38 | 18.64 GB | 23 |
| motorola | 10 | 3.93 GB | 5 |
| official-misc | 5 | 3.66 GB | 3 |
| other | 60 | 9.18 GB | 39 |
| samsung | 75 | 24.85 GB | 36 |
| tv | 7 | 0.40 GB | 6 |
| wear | 4 | 0.19 GB | 3 |
| xda | 36 | 0.10 GB | 35 |

The self-hosted disk must also hold QEMU `system.img`/`data.img` copies while a
ROM boots. `scripts/rom_matrix.py` deletes those images after the proof, but
each shard needs headroom for the largest single ROM in that category.

## 6. What "boots" means

`scripts/rom_boot_proof.py` records:

- serial byte, kernel, init, servicemanager, zygote, SurfaceFlinger,
  `sys.boot_completed`, launcher;
- zygote and SurfaceFlinger alive time (heartbeat);
- a QMP screenshot every 15 seconds.

A ROM passes only when `sys.boot_completed=1` or a launcher activity appears in
logcat, and a captured frame is classified as a real UI frame. The classifier
rejects the QEMU placeholder, black/uniform frames, low-information frames and
the kernel text console. PNGs and logs are uploaded as artifacts; ROM data is
not.

Failures are classified, not generic: `kernel-never-started`, `kernel-panic`,
`init-crash-loop`, `native-services-segfault`, `zygote-died`,
`surfaceflinger-died`, `gralloc-hwc-egl-init-failure`, `fb-ioctl-failure`,
`out-of-memory`, `guest-requested-reboot`, `kernel-console-only` or
`boot-timeout`. The same classification is used by the app Diagnostics and the
CI report.

## 7. Graphics bring-up ladder

Both the app (`GraphicsBringupStage`) and CI
(`scripts/rom_matrix.py`) try the same ordered ladder until a real frame
appears:

1. baseline
2. software gralloc + software GLES (`debug.sf.hw=0`)
3. HWC disabled
4. RGB565 framebuffer
5. RGBA8888 framebuffer
6. BGRA framebuffer
7. lower resolution/density
8. more guest RAM
9. Dalvik JIT off
10. ARMv6 compatibility sysctls
11. alternate kernel/CPU profile

Each attempt is recorded with its stage and cause. If no step works, the result
is `unsupported:<reason>` with evidence, never a generic
"Android graphics not started".

## 8. IPA build

`ios-build.yml` runs on every push and produces only `AEmulator-unsigned.ipa`.
The workflow archives with `CODE_SIGNING_ALLOWED=NO`, packages
`Payload/AEmulator.app`, and fails unless the IPA contains
`Payload/AEmulator.app/AEmulator` and `Payload/AEmulator.app/Info.plist`.
AltStore, SideStore or Sideloadly apply the user's signing identity at install.
There is no certificate, provisioning profile or team-ID secret in this
workflow.
