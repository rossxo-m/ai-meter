#!/usr/bin/env python3
"""Draws the AI Meter app icon (a gauge ring) and writes icons/*.png and icons/icon.ico.

Pure Python (zlib + struct) so it runs anywhere: `python3 tools/make_icons.py` from windows/.
"""
import math
import os
import struct
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "icons")

TRACK = (0x3a, 0x3f, 0x4b)
ARC_START = (0x86, 0xb6, 0xef)
ARC_END = (0x1c, 0x5c, 0xab)
DOT = (0xff, 0xff, 0xff)


def coverage(size, fn, samples=4):
    """Supersampled coverage and colour per pixel; fn(x, y) -> (r, g, b, a) or None."""
    rows = []
    step = 1.0 / samples
    for py in range(size):
        row = bytearray()
        for px in range(size):
            acc = [0.0, 0.0, 0.0, 0.0]
            for sy in range(samples):
                for sx in range(samples):
                    x = (px + (sx + 0.5) * step) / size
                    y = (py + (sy + 0.5) * step) / size
                    c = fn(x, y)
                    if c:
                        a = c[3]
                        acc[0] += c[0] * a
                        acc[1] += c[1] * a
                        acc[2] += c[2] * a
                        acc[3] += a
            n = samples * samples
            alpha = acc[3] / n
            if acc[3] > 0:
                r, g, b = (acc[i] / acc[3] for i in range(3))
            else:
                r = g = b = 0
            row += bytes((int(r), int(g), int(b), int(round(alpha * 255))))
        rows.append(bytes(row))
    return rows


def mix(a, b, t):
    return tuple(a[i] + (b[i] - a[i]) * t for i in range(3))


def gauge(x, y):
    cx, cy = 0.5, 0.5
    dx, dy = x - cx, y - cy
    r = math.hypot(dx, dy)
    outer, inner = 0.46, 0.30
    # Background disc: a dark rounded tile so the ring reads on light and dark taskbars.
    if r <= 0.5:
        base = (0x1b, 0x1f, 0x27, 1.0)
    else:
        return None
    if inner <= r <= outer:
        # Angle clockwise from the top, 0..1.
        angle = (math.atan2(dx, -dy) / (2 * math.pi)) % 1.0
        if angle <= 0.72:
            col = mix(ARC_START, ARC_END, angle / 0.72)
            return (col[0], col[1], col[2], 1.0)
        return (TRACK[0], TRACK[1], TRACK[2], 1.0)
    # A small centre dot.
    if r <= 0.1:
        return (DOT[0], DOT[1], DOT[2], 1.0)
    return base


def png(size, rows):
    raw = b"".join(b"\x00" + row for row in rows)

    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")


def ico(images):
    header = struct.pack("<HHH", 0, 1, len(images))
    offset = 6 + 16 * len(images)
    entries = b""
    data = b""
    for size, blob in images:
        dim = 0 if size >= 256 else size
        entries += struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(blob), offset + len(data))
        data += blob
    return header + entries + data


def main():
    os.makedirs(OUT, exist_ok=True)
    blobs = {}
    for size in (16, 24, 32, 48, 64, 128, 256):
        blobs[size] = png(size, coverage(size, gauge, 4 if size <= 64 else 3))
    with open(os.path.join(OUT, "32x32.png"), "wb") as f:
        f.write(blobs[32])
    with open(os.path.join(OUT, "128x128.png"), "wb") as f:
        f.write(blobs[128])
    with open(os.path.join(OUT, "icon.png"), "wb") as f:
        f.write(blobs[256])
    with open(os.path.join(OUT, "icon.ico"), "wb") as f:
        f.write(ico([(s, blobs[s]) for s in (16, 24, 32, 48, 64, 256)]))
    print("icons written to", os.path.normpath(OUT))


if __name__ == "__main__":
    main()
