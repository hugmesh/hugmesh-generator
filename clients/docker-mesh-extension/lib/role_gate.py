#!/usr/bin/env python3
"""role_gate.py — may this Casdoor login turn this container into a mesh-extension node?

The extension node joins the mesh's Kubernetes cluster as a worker, so the person who
starts it must hold an administrator role at the mesh's own Casdoor. The role is read
from the SIGNED token Casdoor issued after the device-code login, never from a local
file: the old docker mesh node's `role` file is whatever the user typed.

    role_gate.py --token-file T --jwks-file J --issuer URL --client-id ID
                 [--allow ROLE_ADMIN,ROLE_SUPERADMIN] [--now EPOCH]

prints one JSON line and exits 0 when allowed, 3 when refused, 2 on bad usage:
    {"ok": true, "name": "<casdoor name>", "role": "ROLE_ADMIN"}
    {"ok": false, "reason": "..."}

The checks are the platform's live-verified token contract, the same ones the on-device
desktop-sudo mapper applies (specs/etc/hugmesh/desktop-governance/sudo/
desktop-sudo-mapper.py.tmpl; shape pinned by tests/casdoor/test-jwt-custom-token.sh):
JWT-Custom RS256 tokens, `roles` an array of role-name strings, bare or
"<owner>/<name>"-qualified (role objects with a `name` are accepted too), the identity
in `name`. The signature is checked FIRST; nothing in the payload is read before it
passes. Only RS256 is accepted, so a token signed with `none` or with HS256 using the
public key as the secret (algorithm confusion) is refused. Stdlib only.
"""
import argparse
import base64
import hashlib
import hmac
import json
import sys
import time

SKEW = 60  # seconds of clock leeway on exp / nbf
DEFAULT_ALLOW = ("ROLE_ADMIN", "ROLE_SUPERADMIN")
# DER prefix of DigestInfo for SHA-256 (RFC 8017 section 9.2, note 1)
SHA256_DIGESTINFO = bytes.fromhex("3031300d060960864801650304020105000420")


def b64url_decode(s):
    if not isinstance(s, str):
        raise ValueError("not a string")
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def rsa_verify(jwk, signing_input, sig):
    """RSASSA-PKCS1-v1_5 / SHA-256 against a JWK's (n, e)."""
    try:
        n = int.from_bytes(b64url_decode(jwk["n"]), "big")
        e = int.from_bytes(b64url_decode(jwk["e"]), "big")
    except (KeyError, ValueError, TypeError):
        return False
    if n.bit_length() < 2048:
        return False
    k = (n.bit_length() + 7) // 8
    if len(sig) != k:
        return False
    em = pow(int.from_bytes(sig, "big"), e, n).to_bytes(k, "big")
    t = SHA256_DIGESTINFO + hashlib.sha256(signing_input).digest()
    expected = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    return hmac.compare_digest(em, expected)


def role_names(roles):
    """The bare role names in a roles claim (strings, owner/name strings, or objects)."""
    out = []
    if not isinstance(roles, list):
        return out
    for r in roles:
        if isinstance(r, str):
            out.append(r.rsplit("/", 1)[-1])
        elif isinstance(r, dict) and isinstance(r.get("name"), str):
            out.append(r["name"])
    return out


def decide(token, jwks, issuer, client_id, allow, now):
    """(True, name, role) or (False, reason, None)."""
    parts = token.strip().split(".")
    if len(parts) != 3:
        return False, "the token is not a signed JWT", None
    try:
        header = json.loads(b64url_decode(parts[0]))
        sig = b64url_decode(parts[2])
    except (ValueError, UnicodeDecodeError):
        return False, "the token cannot be decoded", None
    if not isinstance(header, dict) or header.get("alg") != "RS256":
        return False, "the token is not RS256-signed (alg %r)" % (header.get("alg") if isinstance(header, dict) else None), None
    keys = [k for k in (jwks.get("keys") or []) if isinstance(k, dict)
            and k.get("kty") == "RSA" and k.get("use", "sig") == "sig"]
    kid = header.get("kid")
    if kid is not None:
        keys = [k for k in keys if k.get("kid") == kid] or keys
    if not keys:
        return False, "the issuer published no RSA signing key", None
    signing_input = (parts[0] + "." + parts[1]).encode("ascii")
    if not any(rsa_verify(k, signing_input, sig) for k in keys):
        return False, "the token's signature does not verify against the issuer's keys", None
    # only now is the payload trusted
    try:
        payload = json.loads(b64url_decode(parts[1]))
    except (ValueError, UnicodeDecodeError):
        return False, "the token payload cannot be decoded", None
    if not isinstance(payload, dict):
        return False, "the token payload is not an object", None
    iss = payload.get("iss")
    if not isinstance(iss, str) or iss.rstrip("/") != issuer.rstrip("/"):
        return False, "the token was issued by %r, not this mesh's Casdoor %s" % (iss, issuer), None
    aud = payload.get("aud")
    auds = [aud] if isinstance(aud, str) else (aud if isinstance(aud, list) else [])
    if client_id not in auds:
        return False, "the token is not for this client (%s)" % client_id, None
    exp = payload.get("exp")
    if not isinstance(exp, (int, float)) or now > exp + SKEW:
        return False, "the token has expired", None
    nbf = payload.get("nbf")
    if isinstance(nbf, (int, float)) and now < nbf - SKEW:
        return False, "the token is not valid yet", None
    name = payload.get("name")
    if not isinstance(name, str) or not name:
        return False, "the token names no user", None
    held = role_names(payload.get("roles"))
    for want in allow:
        if want in held:
            return True, name, want
    return False, "%s holds none of %s (has: %s)" % (name, ", ".join(allow), ", ".join(held) or "no roles"), None


def main(argv):
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--token-file", required=True)
    ap.add_argument("--jwks-file", required=True)
    ap.add_argument("--issuer", required=True)
    ap.add_argument("--client-id", required=True)
    ap.add_argument("--allow", default=",".join(DEFAULT_ALLOW))
    ap.add_argument("--now", type=float, default=None)
    try:
        a = ap.parse_args(argv)
    except SystemExit:
        return 2
    allow = [r.strip() for r in a.allow.split(",") if r.strip()]
    try:
        token = open(a.token_file, encoding="ascii").read()
        jwks = json.load(open(a.jwks_file, encoding="utf-8"))
    except (OSError, ValueError, UnicodeDecodeError) as exc:
        print(json.dumps({"ok": False, "reason": "cannot read the token or the issuer keys: %s" % exc}))
        return 3
    if not isinstance(jwks, dict):
        print(json.dumps({"ok": False, "reason": "the issuer keys are not a JWKS object"}))
        return 3
    ok, what, role = decide(token, jwks, a.issuer, a.client_id, allow,
                            a.now if a.now is not None else time.time())
    if ok:
        print(json.dumps({"ok": True, "name": what, "role": role}))
        return 0
    print(json.dumps({"ok": False, "reason": what}))
    return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
