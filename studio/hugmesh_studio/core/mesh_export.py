"""Encrypted mesh export: one file that carries a saved mesh AND every secret it needs, so it
starts right away on another machine and reaches every service the original did (Qt-free).

WHAT IS IN THE FILE (all of it encrypted; nothing is readable without the key)
  * ``record``  - the saved-mesh record (core/saved_meshes.SavedMesh.to_dict()).
  * ``secrets`` - the values a saved record deliberately leaves out: the tailnet ``auth_key``
    and a set of FILES (the e2e credentials, the vault secrets.json, the egress VPN conf, ...),
    each with the path it came from, its mode and its bytes. The caller names the files; this
    module never goes looking, and tests use made-up data only.
  This is a deliberate exception to saved_meshes' "no secret value is ever written": an export
  is something the operator asked for, to carry a mesh to another machine, and it is sealed.
  The plain saved record keeps its rule.

HOW IT IS SEALED
  * Cipher: AES-256-GCM. A 256-bit symmetric key keeps >= 128-bit strength against a quantum
    attacker (Grover only halves it), so the bulk cipher is already post-quantum. The header is
    authenticated as additional data, so changing any parameter fails the open.
  * Passphrase: scrypt (n=2^17, r=8, p=1, 32-byte salt) -> 256-bit key. Required, >= 12 chars.
  * Post-quantum key establishment (optional, strongly advised for a file that will travel):
    ML-KEM-1024 (FIPS 203, the highest security level). The file is encapsulated to the
    recipient's public key; opening then needs the passphrase AND the private key. The two
    secrets are combined with HKDF-SHA512, so breaking either alone opens nothing.
  RSA-style "4096 bits" figures do not apply to any of this: there is no RSA or elliptic curve
  anywhere in the file's key schedule, which is the point.

Needs python-cryptography >= 47 (ML-KEM); it is optional for the Studio, so every entry point
says plainly when it is missing (``unavailable_reason``) rather than failing deep inside.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import stat
import zlib
from typing import Any, Mapping

FORMAT = "hugmesh-mesh-export"
VERSION = 1
EXTENSION = ".hugmesh-mesh"
KEY_EXTENSION = ".hugmesh-key"
KEY_PUB_EXTENSION = ".hugmesh-pub"
PASSPHRASE_MIN = 12
SCRYPT_N, SCRYPT_R, SCRYPT_P = 2 ** 17, 8, 1
#: Refuse an unreasonable cost when OPENING (a file is untrusted input: a huge n is a DoS).
SCRYPT_N_MAX = 2 ** 20
MAX_FILE_BYTES = 8 * 1024 * 1024
MAX_FILES = 64
KEM_NAME = "ML-KEM-1024"
_INFO = b"hugmesh-mesh-export v1"
_B64 = base64.b64encode


class ExportError(ValueError):
    """A user-facing reason an export could not be made or opened (never a traceback)."""


def unavailable_reason() -> str:
    """"" when the crypto is importable, else why not, in words."""
    try:
        from cryptography.hazmat.primitives.asymmetric import mlkem  # noqa: F401
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # noqa: F401
    except Exception:
        return ("encrypted export needs python-cryptography 47 or newer (it provides the "
                "post-quantum ML-KEM-1024); install it (pip install 'cryptography>=47') and "
                "restart the Studio")
    return ""


def _unb64(s: Any, what: str) -> bytes:
    try:
        return base64.b64decode(str(s), validate=True)
    except Exception as exc:
        raise ExportError(f"the file is damaged ({what})") from exc


# ── keys ───────────────────────────────────────────────────────────────────────────────────
def generate_recipient_keypair() -> tuple[bytes, bytes]:
    """A new ML-KEM-1024 pair: ``(public_key_bytes, private_seed_bytes)``. The public key is
    shared with whoever exports to you; the 64-byte private seed never leaves your machine."""
    why = unavailable_reason()
    if why:
        raise ExportError(why)
    from cryptography.hazmat.primitives.asymmetric import mlkem
    k = mlkem.MLKEM1024PrivateKey.generate()
    return k.public_key().public_bytes_raw(), k.private_bytes_raw()


def write_key_file(path: str, data: bytes, *, private: bool) -> None:
    """A key as base64 text; a private one is created 0600 and never overwritten."""
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    fd = os.open(path, flags, 0o600 if private else 0o644)
    with os.fdopen(fd, "w") as fh:
        fh.write(KEM_NAME + "\n" + _B64(data).decode() + "\n")


def read_key_file(path: str) -> bytes:
    try:
        with open(path, encoding="ascii") as fh:
            lines = fh.read().split()
    except (OSError, UnicodeDecodeError) as exc:
        raise ExportError(f"cannot read the key file: {exc}") from exc
    if len(lines) != 2 or lines[0] != KEM_NAME:
        raise ExportError(f"not a {KEM_NAME} key file")
    return _unb64(lines[1], "key")


# ── the key schedule ───────────────────────────────────────────────────────────────────────
def _derive(passphrase: str, salt: bytes, n: int, r: int, p: int, kem_secret: bytes) -> bytes:
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.kdf.hkdf import HKDF
    pw = hashlib.scrypt(passphrase.encode("utf-8"), salt=salt, n=n, r=r, p=p,
                        maxmem=256 * 1024 * 1024, dklen=32)
    return HKDF(algorithm=hashes.SHA512(), length=32, salt=salt, info=_INFO).derive(
        pw + kem_secret)


def _aad(header: Mapping[str, Any]) -> bytes:
    return json.dumps(header, sort_keys=True, separators=(",", ":")).encode()


# ── the payload ────────────────────────────────────────────────────────────────────────────
def collect_files(paths: Mapping[str, str]) -> dict[str, dict[str, Any]]:
    """Read the named secret files ``{label: path}`` into the payload shape. A path that does
    not exist is skipped (an unused feature has no file); one that is too big or unreadable is
    an error, never a silent gap in a file meant to start a mesh."""
    out: dict[str, dict[str, Any]] = {}
    for label, path in paths.items():
        if not path or not os.path.isfile(path):
            continue
        try:
            if os.path.getsize(path) > MAX_FILE_BYTES:
                raise ExportError(f"{label}: {path} is larger than {MAX_FILE_BYTES // 2**20} MiB")
            with open(path, "rb") as fh:
                data = fh.read()
            mode = stat.S_IMODE(os.stat(path).st_mode)
        except OSError as exc:
            raise ExportError(f"{label}: cannot read {path}: {exc}") from exc
        out[label] = {"path": path, "mode": mode, "b64": _B64(data).decode()}
    return out


def build_payload(record: Mapping[str, Any], *, auth_key: str = "",
                  files: Mapping[str, Mapping[str, Any]] | None = None) -> dict[str, Any]:
    files = dict(files or {})
    if len(files) > MAX_FILES:
        raise ExportError(f"at most {MAX_FILES} secret files")
    return {"record": dict(record), "secrets": {"auth_key": auth_key or "", "files": files}}


# ── seal / open ────────────────────────────────────────────────────────────────────────────
def seal(payload: Mapping[str, Any], passphrase: str, *, recipient_public: bytes = b"") -> str:
    """The export file's text. ``recipient_public`` (an ML-KEM-1024 public key) adds the
    post-quantum second factor."""
    why = unavailable_reason()
    if why:
        raise ExportError(why)
    if len(passphrase) < PASSPHRASE_MIN:
        raise ExportError(f"the passphrase must be at least {PASSPHRASE_MIN} characters")
    from cryptography.hazmat.primitives.asymmetric import mlkem
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    salt, nonce = os.urandom(32), os.urandom(12)
    header: dict[str, Any] = {
        "format": FORMAT, "version": VERSION, "cipher": "AES-256-GCM",
        "kdf": {"name": "scrypt", "n": SCRYPT_N, "r": SCRYPT_R, "p": SCRYPT_P,
                "salt": _B64(salt).decode()},
        "nonce": _B64(nonce).decode(),
    }
    kem_secret = b""
    if recipient_public:
        try:
            pub = mlkem.MLKEM1024PublicKey.from_public_bytes(bytes(recipient_public))
        except Exception as exc:
            raise ExportError(f"that is not a {KEM_NAME} public key") from exc
        kem_secret, ct = pub.encapsulate()
        header["kem"] = {"name": KEM_NAME, "ct": _B64(ct).decode()}
    key = _derive(passphrase, salt, SCRYPT_N, SCRYPT_R, SCRYPT_P, kem_secret)
    body = zlib.compress(json.dumps(payload, sort_keys=True).encode("utf-8"), 9)
    header["ct"] = _B64(AESGCM(key).encrypt(nonce, body, _aad(header))).decode()
    return json.dumps(header, indent=1) + "\n"


def open_sealed(text: str, passphrase: str, *, recipient_private: bytes = b"") -> dict[str, Any]:
    """The payload, or an ExportError. A wrong passphrase, a wrong or missing private key and a
    tampered file all read the same ("cannot be opened"): the file never says which."""
    why = unavailable_reason()
    if why:
        raise ExportError(why)
    from cryptography.hazmat.primitives.asymmetric import mlkem
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    try:
        header = json.loads(text)
        assert isinstance(header, dict)
    except Exception as exc:
        raise ExportError("this is not a HugMesh mesh export") from exc
    if header.get("format") != FORMAT:
        raise ExportError("this is not a HugMesh mesh export")
    if header.get("version") != VERSION or header.get("cipher") != "AES-256-GCM":
        raise ExportError("this export was made by a newer Studio; update to open it")
    kdf = header.get("kdf") or {}
    try:
        n, r, p = int(kdf["n"]), int(kdf["r"]), int(kdf["p"])
        if kdf.get("name") != "scrypt" or not (2 ** 14 <= n <= SCRYPT_N_MAX) or n & (n - 1) \
                or not (1 <= r <= 16) or not (1 <= p <= 4):
            raise ValueError
    except Exception as exc:
        raise ExportError("the file is damaged (key parameters)") from exc
    salt, nonce = _unb64(kdf.get("salt"), "salt"), _unb64(header.get("nonce"), "nonce")
    ct = _unb64(header.get("ct"), "data")
    kem_secret = b""
    kem = header.get("kem")
    if kem:
        if kem.get("name") != KEM_NAME:
            raise ExportError("this export uses a key method this Studio does not know")
        if not recipient_private:
            raise ExportError(f"this export needs your {KEM_NAME} private key file")
        try:
            sk = mlkem.MLKEM1024PrivateKey.from_seed_bytes(bytes(recipient_private))
            kem_secret = sk.decapsulate(_unb64(kem.get("ct"), "key"))
        except ExportError:
            raise
        except Exception as exc:
            raise ExportError("the export cannot be opened with this key and passphrase") from exc
    signed = {k: v for k, v in header.items() if k != "ct"}
    try:
        key = _derive(passphrase, salt, n, r, p, kem_secret)
        body = AESGCM(key).decrypt(nonce, ct, _aad(signed))
        # a bomb-safe inflate: the payload is bounded by what an export can hold
        dec = zlib.decompressobj()
        raw = dec.decompress(body, MAX_FILE_BYTES * 2 + 1)
        if dec.unconsumed_tail or len(raw) > MAX_FILE_BYTES * 2:
            raise ValueError("too large")
        payload = json.loads(raw)
    except Exception as exc:
        raise ExportError("the export cannot be opened with this key and passphrase") from exc
    if not isinstance(payload, dict) or not isinstance(payload.get("record"), dict):
        raise ExportError("the export has no mesh in it")
    return payload


# ── restore ────────────────────────────────────────────────────────────────────────────────
def restore_files(payload: Mapping[str, Any], dest_root: str) -> dict[str, str]:
    """Write the payload's secret files under ``dest_root`` (0700 dirs, 0600 files) and return
    ``{label: written_path}``. The path inside the export is NEVER trusted: each file lands at
    ``<dest_root>/<label>/<basename>``, labels and names are checked, and nothing escapes."""
    out: dict[str, str] = {}
    files = ((payload.get("secrets") or {}).get("files")) or {}
    if not isinstance(files, dict) or len(files) > MAX_FILES:
        raise ExportError("the export's secret files are malformed")
    root = os.path.realpath(dest_root)
    for label, ent in files.items():
        name = os.path.basename(str((ent or {}).get("path") or "")) or "file"
        if (not isinstance(label, str) or not label or label in (".", "..")
                or "/" in label or "\\" in label or "\x00" in label + name
                or name in (".", "..")):
            raise ExportError(f"unsafe secret file name {label!r}")
        d = os.path.join(root, label)
        os.makedirs(d, mode=0o700, exist_ok=True)
        dst = os.path.realpath(os.path.join(d, name))
        if os.path.dirname(dst) != os.path.realpath(d) or os.path.islink(os.path.join(d, name)):
            raise ExportError(f"unsafe secret file name {label!r}")
        data = _unb64((ent or {}).get("b64"), f"file {label}")
        fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.chmod(dst, 0o600)
        out[label] = dst
    return out


# ── from a saved mesh to a file, and back ──────────────────────────────────────────────────
def secret_sources(rec: Mapping[str, Any], generator_dir: str) -> dict[str, str]:
    """``{label: path}`` of every secret file a mesh needs to start and reach its services:
    the e2e credentials and vault secrets.json the record points at, the egress VPN conf, and
    every file under the generator's ``keys-out/`` (vault unseal material, service keys).
    Paths only; :func:`collect_files` does the reading, on the operator's explicit export."""
    out: dict[str, str] = {}
    creds = rec.get("credentials") or {}
    for key, label in (("e2e_file", "e2e-credentials"), ("secrets_json", "vault-secrets")):
        ent = creds.get(key) or {}
        path = str(ent.get("path") or "")
        if path:
            out[label] = path
    vpn = str((rec.get("config") or {}).get("egress_vpn_conf") or "").strip()
    if vpn:
        out["egress-vpn-conf"] = vpn
    keys_out = os.path.join(generator_dir or "", "keys-out")
    if generator_dir and os.path.isdir(keys_out) and not os.path.islink(keys_out):
        n = 0
        for root, dirs, names in os.walk(keys_out):
            dirs[:] = sorted(d for d in dirs if not os.path.islink(os.path.join(root, d)))
            for name in sorted(names):
                full = os.path.join(root, name)
                if os.path.islink(full) or full in out.values():
                    continue
                n += 1
                if n > MAX_FILES - len(out):
                    break
                rel = os.path.relpath(full, keys_out).replace(os.sep, "__")
                out["keys-out__" + rel] = full
    return out


def export_text(rec: Mapping[str, Any], *, generator_dir: str, auth_key: str,
                passphrase: str, recipient_public: bytes = b"") -> str:
    """The whole export: the record, the tailnet auth key and every secret file, sealed."""
    files = collect_files(secret_sources(rec, generator_dir))
    return seal(build_payload(rec, auth_key=auth_key, files=files), passphrase,
                recipient_public=recipient_public)


def import_record(text: str, passphrase: str, *, dest_root: str,
                  recipient_private: bytes = b"") -> tuple[dict[str, Any], str]:
    """Open an export and prepare it for this machine: ``(record_dict, auth_key)``.

    The secret files are restored under ``dest_root`` (0600) and the record's credential
    pointers are rewritten to them, so the mesh can start from the restored files. The record
    gets a FRESH id (an import never replaces a mesh already here) and the caller saves it;
    ``auth_key`` is returned for the caller to put in the environment, and is never written
    into the record (the saved-mesh rule stands for what lives on disk as a record)."""
    from . import saved_meshes
    payload = open_sealed(text, passphrase, recipient_private=recipient_private)
    rec = dict(payload["record"])
    rec["id"] = saved_meshes.new_id()
    rec["follows"] = []
    written = restore_files(payload, dest_root)
    creds = dict(rec.get("credentials") or {})
    for key, label in (("e2e_file", "e2e-credentials"), ("secrets_json", "vault-secrets")):
        if label in written:
            ent = dict(creds.get(key) or {})
            ent.update(path=written[label], copied=False, copy="")
            creds[key] = ent
    rec["credentials"] = creds
    if "egress-vpn-conf" in written:
        cfg = dict(rec.get("config") or {})
        cfg["egress_vpn_conf"] = written["egress-vpn-conf"]
        rec["config"] = cfg
    rec["notes"] = list(rec.get("notes") or []) + [
        "Imported from an encrypted export; its secret files were restored to " + dest_root]
    secrets = payload.get("secrets") or {}
    return rec, str(secrets.get("auth_key") or "")
