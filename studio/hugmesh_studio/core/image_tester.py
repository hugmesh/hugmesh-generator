"""An extra administrator for TEST images, for automated testing (Qt-free).

``cfg.test_admin`` is ``NAME:PUBLIC_KEY_FILE``. ``gen-provision-keys.sh --test-admin``
puts the account on every KEYS stick of the run: it logs in with that SSH key only, has
no password, and an image built with ``--env prod`` refuses to create it.
"""
from __future__ import annotations

import os
import re

LABEL = "Test administrator (test images only)"
WHY = ("Lets a person or an automated tester log in to every machine of this mesh with one "
       "SSH key, as an administrator. It has no password, and production images refuse it.")
_NAME = re.compile(r"[a-z_][a-z0-9_-]{0,31}")
_PUB = re.compile(r"(ssh-|ecdsa-|sk-)\S+ [A-Za-z0-9+/=]+")


def join(name: str, pubkey: str) -> str:
    name, pubkey = name.strip(), pubkey.strip()
    return f"{name}:{pubkey}" if name or pubkey else ""


def split(value: str) -> tuple[str, str]:
    name, _, pub = (value or "").partition(":")
    return name, pub


def problem(cfg) -> str:
    """"" when ``cfg.test_admin`` is unset or usable; otherwise the reason."""
    value = getattr(cfg, "test_admin", "") or ""
    if not value:
        return ""
    name, pub = split(value)
    if getattr(cfg, "env", "test") != "test":
        return f"{LABEL}: only a test build can have one. Clear it, or build with env test."
    if not _NAME.fullmatch(name) or name == "root":
        return f"{LABEL}: '{name}' is not a usable account name (small letters, digits, - and _)."
    try:
        with open(os.path.expanduser(pub), encoding="utf-8", errors="replace") as f:
            lines = [ln for ln in f.read(65536).splitlines() if ln.strip()]
    except OSError:
        return f"{LABEL}: cannot read the public key file '{pub}'."
    if len(lines) != 1 or not _PUB.match(lines[0]):
        return f"{LABEL}: '{pub}' is not a file with one SSH PUBLIC key (it usually ends in .pub)."
    return ""


def genkeys_args(cfg) -> list[str]:
    value = getattr(cfg, "test_admin", "") or ""
    if not value or getattr(cfg, "mode", "") != "mesh":
        return []
    name, pub = split(value)
    return ["--test-admin", f"{name}:{os.path.abspath(os.path.expanduser(pub))}"]
