#!/usr/bin/env python3
"""Cases for clients/docker-mesh-extension/lib/role_gate.py (driven by
tests/scripts/test-mesh-extension-role-gate.sh, which also runs them against mutated
copies). Tokens are real RS256 JWTs signed with OpenSSL; nothing is mocked but the clock.

    mesh_extension_role_gate_cases.py <role_gate.py> <workdir>

prints one "PASS ..." / "FAIL ..." line per case; exit 0 only if every case passes.
"""
import base64
import hashlib
import hmac
import json
import os
import subprocess
import sys

GATE, WORK = sys.argv[1], sys.argv[2]
ISSUER = "https://casdoor.mesh.example"
CLIENT = "app-mesh-extension"
NOW = 1_800_000_000


def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def run(*cmd, data=None):
    return subprocess.run(cmd, input=data, capture_output=True, check=True).stdout


def rsa_key(name):
    key = os.path.join(WORK, name + ".pem")
    if not os.path.exists(key):
        run("openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key)
    mod = run("openssl", "rsa", "-in", key, "-noout", "-modulus").decode().strip().split("=", 1)[1]
    pub = run("openssl", "rsa", "-in", key, "-pubout")
    return key, {"kty": "RSA", "use": "sig", "kid": name, "alg": "RS256",
                 "n": b64u(bytes.fromhex(mod)), "e": "AQAB"}, pub


KEY, JWK, PUB = rsa_key("k1")
OTHER, _, _ = rsa_key("k2")
JWKS = os.path.join(WORK, "jwks.json")
json.dump({"keys": [JWK]}, open(JWKS, "w"))


def jwt(payload, key=KEY, header=None):
    h = header or {"alg": "RS256", "typ": "JWT", "kid": "k1"}
    si = b64u(json.dumps(h).encode()) + "." + b64u(json.dumps(payload).encode())
    sig = run("openssl", "dgst", "-sha256", "-sign", key, data=si.encode())
    return si + "." + b64u(sig)


def claims(**over):
    c = {"iss": ISSUER, "aud": [CLIENT], "exp": NOW + 3600, "nbf": NOW - 10, "iat": NOW - 10,
         "name": "dana", "roles": ["hugmesh/ROLE_USER", "hugmesh/ROLE_ADMIN"]}
    c.update(over)
    return c


def gate(token, *extra):
    tf = os.path.join(WORK, "token")
    open(tf, "w").write(token)
    p = subprocess.run([sys.executable, GATE, "--token-file", tf, "--jwks-file", JWKS,
                        "--issuer", ISSUER, "--client-id", CLIENT, "--now", str(NOW), *extra],
                       capture_output=True, text=True)
    try:
        out = json.loads(p.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        out = {"ok": None, "reason": p.stdout + p.stderr}
    return p.returncode, out


fails = 0


def case(label, token, want_ok, want=None, *extra):
    global fails
    rc, out = gate(token, *extra)
    good = (rc == 0 and out.get("ok") is True) if want_ok else (rc == 3 and out.get("ok") is False)
    if good and want:
        good = want in json.dumps(out)
    print(("  PASS " if good else "  FAIL ") + label + ("" if good else "  -> rc=%s %s" % (rc, out)))
    if not good:
        fails += 1


# allowed
case("an admin's signed token is allowed, naming the admin and the role", jwt(claims()), True, '"name": "dana", "role": "ROLE_ADMIN"')
case("a superadmin is allowed", jwt(claims(roles=["hugmesh/ROLE_SUPERADMIN"])), True, "ROLE_SUPERADMIN")
case("bare role names (no owner prefix) are read too", jwt(claims(roles=["ROLE_ADMIN"])), True)
case("role objects with a name are read too", jwt(claims(roles=[{"owner": "hugmesh", "name": "ROLE_ADMIN"}])), True)
case("a string aud is accepted", jwt(claims(aud=CLIENT)), True)
# refused: who
case("a plain user is refused, naming what they hold", jwt(claims(roles=["hugmesh/ROLE_USER"])), False, "ROLE_USER")
case("a token with no roles is refused", jwt(claims(roles=[])), False, "no roles")
case("a role that merely ends in ADMIN is refused", jwt(claims(roles=["hugmesh/ROLE_GAMES_ADMIN"])), False)
case("an allow-list narrowed to superadmin refuses an admin", jwt(claims()), False, None, "--allow", "ROLE_SUPERADMIN")
case("a token naming no user is refused", jwt(claims(name="")), False, "names no user")
# refused: forged or misdirected
case("a token signed by another key is refused", jwt(claims(), key=OTHER), False, "does not verify")
t = jwt(claims(roles=["hugmesh/ROLE_USER"]))
h, p, s = t.split(".")
forged = h + "." + b64u(json.dumps(claims()).encode()) + "." + s
case("a user's token with the payload swapped for an admin's is refused", forged, False, "does not verify")
case("alg none is refused", b64u(json.dumps({"alg": "none"}).encode()) + "." + b64u(json.dumps(claims()).encode()) + ".", False, "not RS256")
hs_h = b64u(json.dumps({"alg": "HS256", "typ": "JWT"}).encode()) + "." + b64u(json.dumps(claims()).encode())
hs = hs_h + "." + b64u(hmac.new(PUB, hs_h.encode(), hashlib.sha256).digest())
case("HS256 keyed with the public key (algorithm confusion) is refused", hs, False, "not RS256")
case("another issuer's token is refused", jwt(claims(iss="https://casdoor.other.example")), False, "issued by")
case("a token for another client is refused", jwt(claims(aud=["app-user-bff"])), False, "not for this client")
case("an expired token is refused", jwt(claims(exp=NOW - 120)), False, "expired")
case("a token within the clock leeway is allowed", jwt(claims(exp=NOW - 30)), True)
case("a not-yet-valid token is refused", jwt(claims(nbf=NOW + 600)), False, "not valid yet")
case("garbage is refused", "not.a.jwt", False)
sys.exit(1 if fails else 0)
