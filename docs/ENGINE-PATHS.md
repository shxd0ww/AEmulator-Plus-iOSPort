# Engine paths

The app exposes three engine choices. They are deliberately separate: a ROM
must never be reported as running on one engine when another engine actually
booted it.

## A. Full-system QEMU

Status: available locally.

- Boots a real kernel through the UTM SE QEMU frameworks.
- Works with Android-x86, AOSP/GSI images that have a QEMU-capable kernel, and
  custom kernels built for `pc` or `virt`.
- Does not boot stock Samsung/HTC/Motorola phone kernels on generic `pc`/`virt`.
- Display is rendered through QMP screendump; touch is sent through QMP
  `input-send-event`.

The compatibility rule lives in `AppModel.start(_:)`: Android-x86 ISO and
CWM/TWRP ZIP are the formats currently wired to this engine.

## B. Remote engine

Status: protocol boundary only; no host configured.

The upstream engine is Linux-hosted and process-based. A remote host runs it and
the iOS app becomes a display/input client. This keeps the iOS app out of the
Darwin syscall-layer problem while still running vendor ROMs.

Minimum protocol:

1. `POST /v1/sessions` with firmware metadata and a chunked upload.
2. `GET /v1/sessions/{id}/frames` as a WebSocket carrying PPM or JPEG frames,
   width, height and a monotonically increasing sequence number.
3. `POST /v1/sessions/{id}/input` for pointer, touch and key events.
4. `DELETE /v1/sessions/{id}` to stop the host process.
5. Session tokens scoped to one firmware and revoked on stop.

The host must enforce its own sandbox and must not expose the engine to the
public internet without authentication.

## C. Local user-mode engine

Status: blocked on the Darwin host layer.

The source exists in the upstream tree:

- `qemu-x86/qemu/patches/` — QEMU 8.2.4 `arm-linux-user` patches.
- `qemu-x86/qemu/src/` — guest binder, ashmem, framebuffer and related code.
- `native/guest64/<api>/` — native ARM64 engine (`run64.c`, `start.S`).
- `native/guest64/build.sh` — builds `libaemu64_<api>.so` and
  `libbinderd64_<api>.so` for `aarch64-linux-android`.

This is not a full-system machine. It runs guest processes and needs Linux host
behaviour that iOS does not provide: `fork`/`exec`, `seccomp`/`SIGSYS`, `/proc`,
raw syscalls, bionic process semantics and executable mappings.

Port milestones:

1. Build a Darwin-host QEMU user-mode target (or an in-process translator).
2. Run one static ARM32 ELF through a syscall shim.
3. Add dynamic ELF loading and bionic compatibility.
4. Add property service, binder and `binderd`.
5. Add input, audio, graphics and HAL bridges.
6. Boot one vendor ROM end to end.

Until milestone 6, the app must report the user-mode engine as unavailable.
