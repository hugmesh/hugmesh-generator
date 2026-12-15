"""Make a Secure Boot signing key and cert before a build (the operator's ask,
2026-12-14: "the button to make [the Secure Boot files] before we run builds").

The builder already makes a throwaway org key when it is given none
(build-x86-host-stage4.sh, "Generating HugMesh org Secure Boot signing key"), but
that key lives inside one build's output and the next build makes another, so no
two images share a chain. This makes the same kind of key ONCE, where the operator
can see and keep it, named the way a KEYS USB names them (Keys/kernel_key.pem and
kernel_key.der), so --secureboot-key/--secureboot-cert can point at it build after
build.

Same parameters as the builder's own: RSA-4096, SHA-256, 10 years, a self-signed
cert. The key is written owner-only (0600) in an owner-only (0700) folder, and an
existing key is never overwritten.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import time
from dataclasses import dataclass

from . import state_paths

KEY_NAME = "kernel_key.pem"     # private key, PEM (the KEYS USB's name)
CERT_NAME = "kernel_key.der"    # public cert, DER (the KEYS USB's name)
CERT_PEM_NAME = "kernel_key.crt"
DAYS = 3650
CERT_O = "HugMesh Systems"


class SecureBootKeyError(Exception):
    """Why no key was made, in words the Build page shows as is."""


@dataclass(frozen=True)
class MadeKeys:
    folder: str
    key: str
    cert: str


def default_folder(now: float | None = None) -> str:
    """<state dir>/secureboot/<yyyymmdd-hhmmss>: a new folder per press, so a key
    made earlier is never touched."""
    stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime(now))
    return os.path.join(state_paths.state_dir(), "secureboot", stamp)


def _subject(brand: str) -> str:
    clean = "".join(ch for ch in (brand or "") if ch.isalnum() or ch in "-_ .").strip()
    cn = f"HugMesh Secure Boot {clean}".strip()
    return f"/O={CERT_O}/CN={cn}/"


def make(folder: str, brand: str = "", runner=subprocess.run) -> MadeKeys:
    """Make kernel_key.pem (0600) and kernel_key.der in ``folder`` (made 0700).
    Raises SecureBootKeyError when openssl is missing, the folder already holds a
    key, or openssl fails."""
    if runner is subprocess.run and shutil.which("openssl") is None:
        raise SecureBootKeyError(
            "openssl is not installed on this computer, so no Secure Boot key was "
            "made. Install openssl, or leave the fields empty and the builder makes "
            "a throwaway key for this one build.")
    key = os.path.join(folder, KEY_NAME)
    cert = os.path.join(folder, CERT_NAME)
    cert_pem = os.path.join(folder, CERT_PEM_NAME)
    if any(os.path.exists(p) for p in (key, cert, cert_pem)):
        raise SecureBootKeyError(
            f"{folder} already holds a Secure Boot key; it was left as it is.")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    os.chmod(folder, 0o700)
    old = os.umask(0o077)
    try:
        r = runner(["openssl", "req", "-newkey", "rsa:4096", "-nodes", "-sha256",
                    "-keyout", key, "-x509", "-days", str(DAYS),
                    "-subj", _subject(brand), "-out", cert_pem],
                   capture_output=True, text=True, timeout=300)
        if r.returncode == 0:
            r = runner(["openssl", "x509", "-inform", "PEM", "-outform", "DER",
                        "-in", cert_pem, "-out", cert],
                       capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        _remove(key, cert, cert_pem)
        raise SecureBootKeyError(f"openssl could not make the key: {e}") from e
    finally:
        os.umask(old)
    if r.returncode != 0 or not (os.path.isfile(key) and os.path.isfile(cert)):
        _remove(key, cert, cert_pem)
        tail = (r.stderr or r.stdout or "").strip().splitlines()[-1:] or ["no output"]
        raise SecureBootKeyError(f"openssl could not make the key: {tail[0]}")
    os.chmod(key, 0o600)
    return MadeKeys(folder=folder, key=key, cert=cert)


def _remove(*paths: str) -> None:
    for p in paths:
        try:
            os.remove(p)
        except FileNotFoundError:
            pass
