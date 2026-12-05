# CI: building the IPA

Workflow: `.github/workflows/ios-build.yml`.

It has three jobs:

| Job | Runner | When | Output |
|---|---|---|---|
| `core-tests` | `ubuntu-latest` | every push/PR | runs the 27 Swift package tests |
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

Then run the workflow from the **Actions** tab → **iOS build** → **Run workflow**.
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
