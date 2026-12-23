#!/usr/bin/env python3
"""Fail if the rendered application icon is blank.

gen_icons.py exports Mochi (assets/mochi.png) at every size. If the artwork file were
missing from the checkout or the bundle, the generator would fall back to a placeholder
and an installer built from a blank or transparent icon would ship with no usable icon.
Mochi fills well over half of the centre of the 256px icon with opaque pixels; an empty
or transparent image has about none.

    python packaging/check_icon.py build/icons/icon-256.png
"""
from __future__ import annotations

import sys

MIN_OPAQUE = 8000


def opaque_centre(path: str) -> int:
    from PIL import Image

    im = Image.open(path).convert("RGBA")
    w, h = im.size
    px = im.load()
    return sum(
        1
        for x in range(int(w * 0.3), int(w * 0.7))
        for y in range(int(h * 0.3), int(h * 0.7))
        if px[x, y][3] > 200
    )


def main(argv: list[str]) -> int:
    path = argv[1] if len(argv) > 1 else "build/icons/icon-256.png"
    opaque = opaque_centre(path)
    print(f"opaque pixels in the centre of {path}: {opaque} (need more than {MIN_OPAQUE})")
    return 0 if opaque > MIN_OPAQUE else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
