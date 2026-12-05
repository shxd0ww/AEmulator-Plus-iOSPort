# Compatibility matrix

Status meanings: **boots to home** requires a captured non-black home frame and
`sys.boot_completed=1`; **boots with issues** requires a frame but not full
completion; **does not boot** has a classified failure; **untested** has no
supervisor run.

No real vendor ROM has been run through this adapter yet. Do not treat the
rows below as support claims.

| Brand / family | ABI | SDK range | Treble | Adapter result | Evidence |
|---|---|---|---|---|---|
| Google / AOSP / GSI | arm64 | 29-35 | yes | UNVERIFIED | No redistributable GSI boot through this adapter yet. |
| LineageOS | arm64 | 29-35 | yes | UNVERIFIED | No boot run. |
| Android-x86 / BlissOS / Phoenix | x86_64 | 21-35 | mixed | UNVERIFIED through adapter | The separate `qmp-android-smoke` workflow boots Android-x86 4.4 with stock QEMU and captures a UI frame; it does not use this adapter. |
| Samsung One UI / TouchWiz | arm64 | 26-35 | yes | UNVERIFIED | Synthetic Samsung fixture only. |
| Xiaomi MIUI / HyperOS | arm64 | 26-35 | yes | UNVERIFIED | Synthetic inspector path only. |
| Huawei EMUI / Harmony | arm64 | 26-35 | yes | UNVERIFIED | Synthetic inspector path only. |
| OPPO / Realme ColorOS | arm64 | 26-35 | yes | UNVERIFIED | Synthetic inspector path only. |
| vivo Funtouch / OriginOS | arm64 | 26-35 | yes | UNVERIFIED | Synthetic inspector path only. |
| OnePlus OxygenOS | arm64 | 26-35 | yes | UNVERIFIED | Synthetic inspector path only. |
| Motorola | arm64/arm | 23-35 | mixed | UNVERIFIED | Synthetic inspector path only. |
| HTC Sense | arm/arm64 | 14-28 | no/yes | UNVERIFIED | Synthetic inspector path only. |
| Sony Xperia | arm64 | 26-35 | yes | UNVERIFIED | Synthetic inspector path only. |
| LG | arm/arm64 | 19-30 | mixed | UNVERIFIED | Synthetic inspector path only. |
| Nokia / HMD | arm64 | 26-35 | yes | UNVERIFIED | Synthetic inspector path only. |

## Test evidence that does exist

- `CompatInspectorTests` (synthetic OEM ZIP): inspector finds Samsung, SDK 34,
  arm64, Treble, forceencrypt, dm-verity, init scripts and fstab.
- `CompatInspectorTests.testBootGlueNeutralizesOemTraps`: adapter removes the
  encryption/verity fstab lines, disables radio/camera services, keeps
  SurfaceFlinger, writes the bundle and leaves the source ZIP untouched.
- `BootSupervisorTests`: panic, display inactive, init loop, success and
  non-success frame classification.
- Existing `QMP Android-x86 display` workflow (run `47578991772`): independent
  QEMU display proof. The artifact is the Android 4.4 setup wizard, not a home
  screen and not an adapter proof.
- `AArch64 virtio-gpu profile` job (run `47578991772`, artifact
  `15956893548`): open Alpine Linux, not Android; proves the aarch64
  virtio-gpu/input profile and framebuffer capture.
- `compat-fixture-bundle` artifact `15956844506`: CI-generated adapter bundle
  from the synthetic OEM ZIP.
