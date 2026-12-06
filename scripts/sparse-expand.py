#!/usr/bin/env python3
"""Expand a Gate 2 Android sparse fixture to a raw disk."""
import struct
import sys

src = open(sys.argv[1], 'rb').read()
magic, major, minor, file_hdr, chunk_hdr, blk, total_blocks, total_chunks, checksum = struct.unpack_from('<IHHHHIIII', src, 0)
if magic != 0xED26FF3A or major != 1:
    raise SystemExit("not a supported sparse image")
out = bytearray(total_blocks * blk)
logical_block = 0
off = file_hdr
for _ in range(total_chunks):
    typ, reserved, blocks, total = struct.unpack_from('<HHII', src, off)
    payload = src[off + chunk_hdr:off + total]
    if typ == 0xCAC1:
        out[logical_block * blk:(logical_block + blocks) * blk] = payload[:blocks * blk]
    elif typ == 0xCAC2:
        fill = payload[:4]
        out[logical_block * blk:(logical_block + blocks) * blk] = fill * (blocks * blk // 4)
    logical_block += blocks
    off += total
open(sys.argv[2], 'wb').write(out)
