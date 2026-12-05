#!/usr/bin/env python3
"""Report the container format of the upstream engine binaries.

Usage:
    python3 scripts/engine_audit.py /path/to/AEmulator-Plus

The point is to make the iOS blocker checkable: the engine ships ELF
AArch64 files, not Mach-O, so iOS cannot load or exec them.
"""

import argparse
import os
import struct
import sys

MACHINES = {0x03: "x86", 0x28: "ARM", 0x3E: "x86-64", 0xB7: "AArch64"}
TYPES = {1: "REL", 2: "EXEC", 3: "DYN", 4: "CORE"}


def describe(path):
    with open(path, "rb") as handle:
        header = handle.read(64)
    if len(header) < 64 or header[:4] != b"\x7fELF":
        return "not ELF"
    elf_class = header[4]
    data = header[5]
    e_type = struct.unpack_from("<H", header, 16)[0]
    e_machine = struct.unpack_from("<H", header, 18)[0]
    return (
        f"ELF{'64' if elf_class == 2 else '32'} "
        f"{'LE' if data == 1 else 'BE'} "
        f"{TYPES.get(e_type, str(e_type))} "
        f"{MACHINES.get(e_machine, hex(e_machine))}"
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("upstream", help="path to the upstream AEmulator-Plus checkout")
    args = parser.parse_args()

    root = os.path.join(args.upstream, "app", "src", "main", "jniLibs", "arm64-v8a")
    if not os.path.isdir(root):
        sys.exit(f"not found: {root}")

    names = sorted(
        name
        for name in os.listdir(root)
        if name.endswith(".so") and ("qemu" in name or "aemu" in name or "binder" in name)
    )
    if not names:
        sys.exit(f"no engine binaries in {root}")

    for name in names:
        print(f"{name:32} {describe(os.path.join(root, name))}")

    print("\niOS loads Mach-O only; ELF files above cannot be dlopen'ed or exec'ed.")


if __name__ == "__main__":
    main()
