# Binder on iOS: audit and decision

## What the upstream app does

The upstream AEmulator Plus engine is **not** a kernel-binder port. Its
`native/guest64/<api>/` directories contain a user-space daemon:

- `binderd.c` — one `epoll` loop, one `SOCK_SEQPACKET` connection per guest
  thread, and a transaction/node/thread model.
- `bclient.c` — the guest-process front end that forwards `/dev/binder`
  ioctls and `BC_*` command streams to the daemon.
- `bproto.h` — the wire protocol (`OP_HELLO`, `OP_BCS`, `OP_TXN`, `OP_READ`,
  `BC_AEMU_FREE`, etc.).

The guest therefore talks to a normal Unix-domain socketpair, not to a binder
driver in the host kernel. That is the important architectural fact for iOS:
**a user-space binder is possible; a kernel binder driver is not needed for
this design.**

## What iOS already provides

- `AF_UNIX` / `SOCK_SEQPACKET`
- `SCM_RIGHTS` descriptor passing
- `kqueue` (used instead of `epoll`)
- `shm_open` / `mmap` (used instead of `memfd_create` and ashmem)
- POSIX threads and file descriptors

## Porting blockers

| Upstream need | iOS replacement | Status |
|---|---|---|
| `memfd_create` for large transactions | `shm_open` + `unlink`, or an app-container temp file | not implemented |
| `epoll` loop | `kqueue` | not implemented |
| `SCM_RIGHTS` fd passing | supported by Darwin | transport verified |
| `/dev/binder` ioctl front end | guest-side socket bridge | not implemented |
| ashmem | `shm_open`/`mmap` | not implemented |
| `servicemanager` / `hwservicemanager` | Android userspace binaries; need the guest linker and init | blocked on bionic/init |
| SELinux, ucred, `SO_PEERSEC` | stubs / Darwin equivalents | not implemented |

## Current deliverable

`aemu_binder.c` implements and tests the transport primitive:

- `aemu_binder_pair()` creates a `SOCK_SEQPACKET` pair.
- `aemu_binder_send()` / `aemu_binder_receive()` preserve message boundaries.
- `aemu_binder_close()` closes both endpoints.

The test in `tests/aemu_test.c` sends a frame and verifies the exact bytes on
the daemon endpoint, on macOS and in the iOS static library build.

## Decision

Port the **user-space binderd** design, not a kernel binder. The next work is
the `kqueue` + `shm_open` rewrite of `binderd.c`, then the guest `/dev/binder`
front end. Until that exists, the app must not claim that Android services or
vendor HALs work.
