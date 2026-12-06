# CI: building the IPA

Workflow: `.github/workflows/ios-build.yml`.

It has three jobs:

| Job | Runner | When | Output |
|---|---|---|---|
| `core-tests` | `ubuntu-24.04` | every push/PR | runs the Swift package tests |
| `arm32-virt-kernel` | `ubuntu-24.04` | every push/PR | builds the generic ARMv7 kernel, init and probe initramfs |
| `fast-profile-and-snapshot` | `ubuntu-24.04` | every push/PR | fast-profile boot and snapshot resume evidence |
| `armv7-rom-boot-gate` | `ubuntu-24.04` | every push/PR | real ARMv7 CWM/TWRP service-liveness gate |
| `build-unsigned-ipa` | macOS | every push/PR | `AEmulator-unsigned-ipa` artifact |
| `build-signed-ipa` | macOS | manual, `SIGN_IOS=true` | `AEmulator-signed-ipa` artifact |

## 1. Unsigned IPA (no Apple account needed)

The `build-unsigned-ipa` job always runs. It builds the app for a real device,
packages `Payload/AEmulator.app` into an `.ipa`, and uploads it as an artifact.

To install it:

1. Download `AEmulator-unsigned-ipa` from the workflow run's **Artifacts**.
2. Install **AltStore**, **SideStore**, or **Sideloadly** on your iPhone/PC.
3. Use that tool to sign and install the unsigned `.ipa` with your Apple ID
   (free Apple ID works; it must be re-signed every 7 days).

An unsigned IPA cannot be installed by double-clicking — it must be signed first.
That is why the tool is required.

## 2. Signed IPA (optional, needs your Apple credentials)

Create these **repository secrets** (Settings → Secrets and variables → Actions):

| Secret | What it is |
|---|---|
| `BUILD_CERTIFICATE_BASE64` | your `.p12` signing certificate, base64-encoded |
| `P12_PASSWORD` | password for the `.p12` |
| `PROVISIONING_PROFILE_BASE64` | your `.mobileprovision`, base64-encoded |
| `KEYCHAIN_PASSWORD` | any random password for the temporary keychain |
| `APPLE_TEAM_ID` | your 10-character Team ID |
| `BUNDLE_ID` | a bundle id you own, e.g. `app.aemu.ios` |

Create the repository **variable** `SIGN_IOS` = `true` (Settings → Secrets and
variables → Actions → Variables).

Encode files on macOS/Linux:

```sh
base64 -i certificate.p12 | pbcopy          # macOS
base64 -w0 certificate.p12                  # Linux, copy the output
base64 -i profile.mobileprovision | pbcopy  # macOS
```

Then run the workflow from the **Actions** tab → **iOS build** → **Run workflow**
and set `sign` to `true` (or set the `SIGN_IOS` repository variable to `true`).
The signed `.ipa` appears as the `AEmulator-signed-ipa` artifact.

## 3. macOS runner troubleshooting

If the two macOS jobs are **cancelled within seconds** with no runner assigned
and empty logs, GitHub is not giving the repository a macOS runner. Fix one of:

- **Enable macOS minutes:** GitHub → Settings → Billing → add a payment method /
  raise the spending limit. (macOS runners are not free on every plan.)
- **Use a self-hosted Mac:** register a Mac as a runner, then set the repository
  variable `MACOS_RUNNER_LABEL` to its label (e.g. `self-hosted-macos`). The
  workflow uses `${{ vars.MACOS_RUNNER_LABEL || 'macos-latest' }}` for both macOS jobs.
- **Run locally on a Mac:** `cd ios && xcodegen generate && xcodebuild ...`.

The `core-tests` job on Ubuntu is unaffected and will still validate the code.

## 4. Notes

- The app target is iOS 16+. The simulator destination is `iPhone 15, OS=latest`.
- `xcodegen` generates `AEmulator.xcodeproj` from `ios/project.yml`; the project
  file is intentionally not committed.
- The build is unsigned by default, so `CODE_SIGNING_ALLOWED=NO` is set for the
  archive and test steps. The signed job imports the certificate and profile
  first and lets `xcodebuild` sign.

## 5. Fast-profile boot and snapshot benchmark

The `fast-profile-and-snapshot` job runs `scripts/fastboot-ci.sh` on Linux.
It boots the ARM32 kernel with the light QEMU profile, records the kernel,
init, first-frame and `sys.boot_completed` times, saves a qcow2 VM snapshot,
then boots again with `-loadvm` to exercise snapshot resume. Evidence is
uploaded as `fast-profile-snapshot`.

Without a real ROM the job uses the repository's synthetic CWM fixture. That
fixture proves the QEMU arguments, ext2 `/data`, initramfs, frame capture and
snapshot path. It is not evidence that a phone-brand ROM reached its launcher.
The kernel fbdev patches also route `fb_write()` and `FBIOPAN_DISPLAY` through
the virtio-gpu dirty callback; without that the host frame stayed black even
though `/dev/fb0` accepted writes. The synthetic fixture now reaches its first
valid 1280x800 frame in about 2.3 s and resumes from the snapshot in about
0.25 s. The job fails if either the cold boot or the resume produces no valid
frame.
Set the repository variable `CM7_ROM_URL` to a CWM/TWRP ZIP to benchmark a
real ROM instead. Only a captured launcher frame together with
`sys.boot_completed=1` is treated as a home-screen result.

## 6. ARMv7 ROM service-liveness gate

`armv7-rom-boot-gate` runs `scripts/armv7-rom-boot-gate.sh`. Set the repository
variable `NOVARA_ROM_URL` (or `CM7_ROM_URL`) to the CWM/TWRP ZIP. The job fails
if the serial log contains `status = 0000000b`, if `/dev/__properties__` was
created with the wrong type, or if `AEMU: alive ... servicemanager=up` never
appears. This is the regression gate for the Novara_OS native-service SIGSEGV
loop; a synthetic fixture is not accepted as a real-ROM result.
