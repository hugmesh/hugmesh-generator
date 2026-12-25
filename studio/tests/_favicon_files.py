"""Small icon files of every accepted kind, built from their specifications, for the tab
icon tests (hugmesh-generator#1587). Pure stdlib; each one is a file a browser opens."""
from __future__ import annotations

import base64
import struct
import zlib


def png(w: int = 32, h: int | None = None) -> bytes:
    h = w if h is None else h

    def chunk(t: bytes, d: bytes) -> bytes:
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))

    raw = b"".join(b"\0" + bytes([200, 60, 90, 255]) * w for _ in range(h))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def ico(*sides: int) -> bytes:
    """An ICO holding one PNG picture per side (a width byte of 0 means 256)."""
    sides = sides or (16, 32)
    pics = [png(s) for s in sides]
    out = struct.pack("<HHH", 0, 1, len(pics))
    off = 6 + 16 * len(pics)
    for s, p in zip(sides, pics):
        out += struct.pack("<BBBBHHII", s % 256, s % 256, 0, 0, 1, 32, len(p), off)
        off += len(p)
    return out + b"".join(pics)


def gif(w: int = 32, h: int | None = None) -> bytes:
    h = w if h is None else h
    return (b"GIF89a" + struct.pack("<HH", w, h) + b"\x80\x00\x00" + b"\xff\x00\x00\x00\x00\xff"
            + b"\x2c" + struct.pack("<HHHH", 0, 0, w, h) + b"\x00\x02\x02\x44\x01\x00\x3b")


def webp_lossless(w: int = 32, h: int | None = None) -> bytes:
    """A VP8L header (the size fields the sniffers read) inside a RIFF/WEBP container."""
    h = w if h is None else h
    bits = (w - 1) | ((h - 1) << 14)
    body = b"\x2f" + struct.pack("<I", bits) + b"\x00" * 8
    chunk = b"VP8L" + struct.pack("<I", len(body)) + body
    return b"RIFF" + struct.pack("<I", 4 + len(chunk)) + b"WEBP" + chunk


def data_uri(data: bytes, mime: str = "image/png") -> str:
    return f"data:{mime};base64," + base64.b64encode(data).decode("ascii")
