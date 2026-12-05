#!/usr/bin/env python3
"""Convert the engine's binary PPM framebuffer proof to PNG without Pillow."""
import struct
import sys
import zlib


def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)


def main(source, destination):
    raw = open(source, "rb").read()
    if not raw.startswith(b"P6"):
        raise SystemExit("not a P6 PPM")
    parts = raw.split(b"\n", 3)
    width, height = map(int, parts[1].split())
    pixels = parts[3]
    stride = width * 3
    scanlines = b"".join(b"\x00" + pixels[y * stride:(y + 1) * stride] for y in range(height))
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(scanlines, 9))
    png += chunk(b"IEND", b"")
    open(destination, "wb").write(png)
    print(f"{destination}: {width}x{height}, {len(png)} bytes")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
