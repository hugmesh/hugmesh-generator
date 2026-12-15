"""A strong Login Password the Studio can make for the operator (2026-12-14 ask).

The image's Login Password is typed at a greeter, so it is made to be typed: four
groups of five characters from an alphabet with no look-alikes (no 0/O, 1/l/I),
separated by hyphens, about 98 bits from ``secrets``. It is never saved: the wizard
keeps it in memory only, to show on the build screen, like a typed one.
"""
from __future__ import annotations

import secrets

#: lower-case letters and digits without the ones that read as each other
ALPHABET = "abcdefghijkmnpqrstuvwxyz23456789"
GROUPS, GROUP_LEN = 4, 5


def generate() -> str:
    return "-".join("".join(secrets.choice(ALPHABET) for _ in range(GROUP_LEN))
                    for _ in range(GROUPS))
