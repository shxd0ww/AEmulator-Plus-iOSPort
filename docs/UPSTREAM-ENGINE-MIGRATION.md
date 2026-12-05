# AEmulator engine migration

## Constraint

New engine work uses only the AEmulator Plus source:

- `qemu-x86/qemu/patches/` — patched QEMU 8.2.4 `arm-linux-user`
- `qemu-x86/qemu/src/` — guest binder, ashmem, framebuffer and related code
- `native/guest64/<api>/` — native ARM64 engine
- `native/guest64/build.sh` — Android engine build

UTM QEMU frameworks and the UTM fetch/build scripts are legacy. They stay only
until the AEmulator engine reaches the first working ROM, then they are removed.
No new engine code may call into UTM.

## What the source is

The AEmulator engine is a user-mode engine. It does not boot a guest kernel. It
runs Android processes and needs a Linux host ABI, `fork`/`exec`,
`seccomp`/`SIGSYS`, `/proc`, bionic process semantics and executable mappings.
iOS is Darwin and does not provide that host model. The port therefore needs a
Darwin host layer; it is not a binary swap.

## Milestones

0. Source contract: verify the upstream tree and its user-mode build.
1. Darwin host layer: run one static ARM32 ELF in-process.
2. Dynamic ELF loading and bionic compatibility.
3. Property service, binder and `binderd`.
4. Input, audio, graphics and HAL bridges.
5. One real AOSP/LineageOS ROM boots to a framebuffer.
6. One vendor ROM (TouchWiz/Sense/MIUI) boots.

### Current host-layer pieces

- `GuestELF` parses ELF32 little-endian ARM loadable segments and entry point.
- `GuestPathResolver` normalizes absolute guest paths under an image root and
  rejects escape attempts.

These are deliberately independent of QEMU. They are the loader/path primitives
the in-process runner will call before the QEMU translator is wired in.

Until milestone 5, the full-system engine remains the only local engine and the
user-mode option stays explicitly unavailable. Do not label a UTM boot as the
AEmulator engine.

## Source verification

```bash
AEMULATOR_UPSTREAM=/path/to/AEmulator-Plus \
  ./scripts/verify-aemulator-engine-source.sh
```

The check fails if the tree is missing the user-mode QEMU patches, the added
`qemu/src` code, the native `guest64` engine, or if the build script enables
full-system QEMU.
