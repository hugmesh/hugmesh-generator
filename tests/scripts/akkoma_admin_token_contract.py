#!/usr/bin/env python3
"""akkoma_admin_token_contract.py — the Akkoma admin bearer for admin-bff (#1644).

Run by tests/scripts/test-akkoma-admin-token.sh. Two halves, each a PASS/FAIL line:

  static ROOT       the wiring, read from the manifests: the Job is rendered by the
                    akkoma kustomization; it writes the Vault doc and property the
                    akkoma-admin ExternalSecret reads; admin-bff maps that Secret onto
                    the env var Spring binds to homeserver.admin.akkoma-token, as an
                    OPTIONAL ref, and does not arm the suspend seam; the network
                    policies admit the Job's pod to akkoma and akkoma-db; Akkoma's
                    config turns on configurable_from_database (the admin config API
                    the adapter calls refuses every call without it).
  behave ROOT [SCRIPT]
                    runs mint.py (extracted from the ConfigMap, or SCRIPT, a mutated
                    copy) against a fake Akkoma, a fake Vault and a fake pleroma_ctl,
                    through every path that matters: first mint, re-run, revoked
                    token, a name a person already owns, an expiring token, a lost
                    admin flag, no Vault token, Vault over https without a CA, and a
                    Vault outage. Secrets must never reach the output.

Stdlib + PyYAML. No network beyond 127.0.0.1, no docker. Exit 1 if a check failed.
"""
import http.server
import json
import os
import re
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

import yaml

FAILED = []


def ok(tag, msg):
    print("  PASS [%s] %s" % (tag, msg))


def fail(tag, msg):
    print("  FAIL [%s] %s" % (tag, msg))
    FAILED.append(tag)


def check(tag, cond, good, badmsg):
    ok(tag, good) if cond else fail(tag, badmsg)


def docs(path):
    with open(path, encoding="utf-8") as fh:
        return [d for d in yaml.safe_load_all(fh) if d]


def find(ds, kind, name):
    for d in ds:
        if d.get("kind") == kind and (d.get("metadata") or {}).get("name") == name:
            return d
    return None


AK = "specs/cluster/manifests/akkoma"
JOB_FILE = AK + "/admin-token-job.yaml"
ESO_FILE = "specs/cluster/manifests/external-secrets/akkoma-externalsecrets.yaml"
BFF_FILE = "specs/cluster/manifests/admin-bff-api/deployment.yaml"
NETPOL_FILE = "specs/cluster/manifests/networkpolicy/homeserver-isolation.yaml"


def mint_source(root):
    cm = find(docs(os.path.join(root, JOB_FILE)), "ConfigMap", "akkoma-admin-token-script")
    return (cm or {}).get("data", {}).get("mint.py")


def spring_env_name(prop):
    """Spring Boot's environment-variable form of a canonical property name."""
    return prop.replace(".", "_").replace("-", "_").upper()


# ── static ───────────────────────────────────────────────────────────────────
def static(root):
    job_docs = docs(os.path.join(root, JOB_FILE))
    job = find(job_docs, "Job", "akkoma-admin-token")
    if not job:
        fail("job", "no Job akkoma-admin-token in %s" % JOB_FILE)
        return
    kust = yaml.safe_load(open(os.path.join(root, AK, "kustomization.yaml")))
    check("rendered", "admin-token-job.yaml" in (kust.get("resources") or []),
          "the akkoma kustomization renders admin-token-job.yaml",
          "admin-token-job.yaml is not in the akkoma kustomization's resources")
    pod = job["spec"]["template"]
    c = [x for x in pod["spec"]["containers"] if x["name"] == "mint"]
    if not c:
        fail("job", "the Job has no container named mint")
        return
    env = {e["name"]: e.get("value") for e in c[0].get("env", [])}
    src = mint_source(root) or ""
    m = re.search(r'VAULT_DOC = "([^"]+)"', src)
    doc = m.group(1) if m else None
    written = "%s/%s" % (env.get("VAULT_KV_BASE"), doc)

    es = find(docs(os.path.join(root, ESO_FILE)), "ExternalSecret", "akkoma-admin")
    refs = [(d["secretKey"], d["remoteRef"]["key"], d["remoteRef"].get("property"))
            for d in (es or {}).get("spec", {}).get("data", [])]
    check("vault-path", refs == [("token", written, "token")] and '"token": token' in src,
          "the Job writes %s property token, exactly what the akkoma-admin ExternalSecret reads" % written,
          "the Job's Vault doc or property differs from what the akkoma-admin ExternalSecret "
          "reads (values not printed: they name Secret keys)")
    check("vault-base", (job["metadata"].get("annotations") or {}).get("platform.hugmesh.net/vault-base")
          == env.get("VAULT_KV_BASE"),
          "the Job's vault-base annotation and VAULT_KV_BASE agree (the brand carrier)",
          "the Job's vault-base annotation and VAULT_KV_BASE differ")
    check("rpc", env.get("PLEROMA_CTL_RPC_DISABLED") == "true",
          "pleroma_ctl runs in-pod against the DB (PLEROMA_CTL_RPC_DISABLED=true)",
          "PLEROMA_CTL_RPC_DISABLED is not true: pleroma_ctl would try to rpc a node this pod lacks")
    vols = {v["name"]: v for v in pod["spec"]["volumes"]}
    check("vault-creds", (vols.get("vault-token", {}).get("secret") or {}).get("secretName") == "vault-token"
          and (vols.get("vault-ca", {}).get("secret") or {}).get("secretName") == "vault-ca",
          "the Job mounts this namespace's vault-token and vault-ca Secrets",
          "the Job does not mount vault-token and vault-ca")
    check("hook", (job["metadata"].get("annotations") or {}).get("argocd.argoproj.io/hook") == "PostSync",
          "the Job is an ArgoCD PostSync hook (runs after akkoma is healthy)",
          "the Job is not a PostSync hook")

    dep = find(docs(os.path.join(root, BFF_FILE)), "Deployment", "hugmesh-admin-bff-api")
    if not dep:
        fail("bff", "no Deployment hugmesh-admin-bff-api in %s" % BFF_FILE)
        return
    want = spring_env_name("homeserver.admin.akkoma-token")
    hits, armed = [], []
    for ct in dep["spec"]["template"]["spec"]["containers"]:
        for e in ct.get("env", []) or []:
            if e["name"] == want:
                hits.append(e)
            if e["name"] == "HOMESERVER_ADMIN_ENABLED" and str(e.get("value")).lower() == "true":
                armed.append(ct["name"])
    ref = ((hits[0].get("valueFrom") or {}).get("secretKeyRef") or {}) if len(hits) == 1 else {}
    check("bff-env", ref.get("name") == "akkoma-admin" and ref.get("key") == "token" and ref.get("optional") is True,
          "admin-bff maps Secret akkoma-admin/token onto %s, optional" % want,
          "admin-bff has %d %s entr(ies), not one optional secretKeyRef to akkoma-admin/token"
          % (len(hits), want))
    want_file = spring_env_name("homeserver.admin.akkoma-token-file")
    spec = dep["spec"]["template"]["spec"]
    vol = next((v for v in spec.get("volumes", []) or []
                if (v.get("secret") or {}).get("secretName") == "akkoma-admin"), None)
    files, mounts = [], []
    for ct in spec["containers"]:
        for e in ct.get("env", []) or []:
            if e["name"] == want_file:
                files.append(e.get("value"))
        for m in ct.get("volumeMounts", []) or []:
            if vol and m.get("name") == vol["name"]:
                mounts.append(m)
    mount = mounts[0] if len(mounts) == 1 else {}
    check("bff-file", vol is not None and vol["secret"].get("optional") is True
          and len(files) == 1 and bool(mount) and "subPath" not in mount and mount.get("readOnly") is True
          and str(files[0]) == mount.get("mountPath", "").rstrip("/") + "/token",
          "admin-bff mounts Secret akkoma-admin (optional, a read-only directory, no subPath) and %s "
          "names its token key, so a token that arrives later needs no restart" % want_file,
          "admin-bff does not mount Secret akkoma-admin as an optional read-only directory with %s "
          "pointing at its token key (%d volume(s), %d mount(s), %d %s entr(ies))"
          % (want_file, int(vol is not None), len(mounts), len(files), want_file))
    check("bff-seam", not armed,
          "the account-suspension seam stays off (HOMESERVER_ADMIN_ENABLED not true)",
          "HOMESERVER_ADMIN_ENABLED is true in %s: this change must not arm the suspend seam" % armed)

    label = pod["metadata"]["labels"].get("app")
    np = docs(os.path.join(root, NETPOL_FILE))
    for name in ("homeserver-isolation-akkoma", "homeserver-isolation-akkoma-db"):
        p = find(np, "NetworkPolicy", name) or {}
        froms = [f.get("podSelector", {}).get("matchLabels", {}).get("app")
                 for r in p.get("spec", {}).get("ingress", []) for f in r.get("from", [])]
        check("netpol", label in froms,
              "%s admits the Job's pod (app: %s)" % (name, label),
              "%s does not admit app: %s; the Job could not reach it" % (name, label))

    text = open(os.path.join(root, AK, "akkoma.yaml"), encoding="utf-8").read()
    cm = find(docs(os.path.join(root, AK, "akkoma.yaml")), "ConfigMap", "akkoma-config")
    exs = "\n".join(l for l in (cm or {}).get("data", {}).get("config.exs", "").splitlines()
                    if not l.strip().startswith("#"))
    check("config-db", re.search(r"config\s+:pleroma,\s*configurable_from_database:\s*true\b", exs) is not None,
          "akkoma-config sets configurable_from_database: true (the admin config API works)",
          "akkoma-config does not set configurable_from_database: true; every rule write is refused")
    del text


# ── behave: fakes ────────────────────────────────────────────────────────────
def kinds(w):
    """The event log without values: argv carries the (fake) password."""
    return [e[0] if e[0] != "ctl" else "ctl " + " ".join(e[1][:2]) for e in w.events]


class World:
    def __init__(self):
        self.lock = threading.Lock()
        self.users = {}            # nick -> {"password", "admin"}
        self.tokens = {}           # token -> nick
        self.apps = 0
        self.vault = None          # dict or None (404)
        self.vault_token = "vault-root-token-xyz"
        self.vault_down = False
        self.events = []           # ordered: ("vault-write", keys) / ("ctl", argv) / ("app",) / ("grant",)
        self.expires_in = 0
        self.ctl_new_fails = False
        self.n = 0

    def new_token(self, nick):
        self.n += 1
        t = "akkoma-bearer-%d-secretvalue" % self.n
        self.tokens[t] = nick
        return t


class Handler(http.server.BaseHTTPRequestHandler):
    world = None

    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n).decode() if n else ""

    def do_GET(self):
        w = self.world
        with w.lock:
            if self.path.startswith("/v1/"):
                return self._vault("GET")
            if self.path == "/api/v1/accounts/verify_credentials":
                tok = (self.headers.get("Authorization") or "")[len("Bearer "):]
                nick = w.tokens.get(tok)
                if not nick or nick not in w.users:
                    return self._send(401, {"error": "Invalid credentials."})
                return self._send(200, {"username": nick, "pleroma": {"is_admin": w.users[nick]["admin"]}})
            return self._send(404, {})

    def do_POST(self):
        w = self.world
        with w.lock:
            if self.path.startswith("/v1/"):
                return self._vault("POST")
            if self.path == "/_ctl":
                return self._ctl(json.loads(self._body()))
            form = dict(urllib.parse.parse_qsl(self._body()))
            if self.path == "/api/v1/apps":
                w.apps += 1
                w.events.append(("app",))
                return self._send(200, {"client_id": "cid%d" % w.apps, "client_secret": "csecret%d-hidden" % w.apps})
            if self.path == "/oauth/token":
                u = w.users.get(form.get("username"))
                if form.get("grant_type") != "password" or not u or u["password"] != form.get("password"):
                    return self._send(400, {"error": "Invalid credentials"})
                w.events.append(("grant",))
                out = {"access_token": w.new_token(form["username"]), "scope": form.get("scope", "")}
                if w.expires_in:
                    out["expires_in"] = w.expires_in
                return self._send(200, out)
            return self._send(404, {})

    def _vault(self, method):
        w = self.world
        if w.vault_down:
            return self._send(500, {"errors": ["sealed"]})
        if self.headers.get("X-Vault-Token") != w.vault_token:
            return self._send(403, {"errors": ["permission denied"]})
        if self.path != "/v1/secret/data/hugmesh/akkoma-admin":
            return self._send(404, {"errors": []})
        if method == "GET":
            if w.vault is None:
                return self._send(404, {"errors": []})
            return self._send(200, {"data": {"data": dict(w.vault)}})
        new = json.loads(self._body())["data"]
        old = dict(w.vault or {})
        w.vault = dict(new)
        w.events.append(("vault-write", sorted(k for k in new if new.get(k) != old.get(k))))
        return self._send(200, {"data": {"version": 1}})

    def _ctl(self, argv):
        w = self.world
        w.events.append(("ctl", argv))
        if argv[:2] == ["user", "list"]:
            lines = ["internal.fetch moderator: false, admin: false, locked: false, is_active: true"]
            lines += ["%s moderator: false, admin: %s, locked: false, is_active: true"
                      % (n, str(u["admin"]).lower()) for n, u in w.users.items()]
            return self._send(200, {"rc": 0, "out": "\n".join(lines) + "\n"})
        if argv[:2] == ["user", "new"]:
            nick = argv[2]
            pw = argv[argv.index("--password") + 1] if "--password" in argv else ""
            # The real task prints the summary, password included.
            out = "A user will be created:\n  - nickname: %s\n  - password: %s\n" % (nick, pw)
            if nick in w.users or w.ctl_new_fails:
                return self._send(200, {"rc": 1, "out": out + "nickname has already been taken\n"})
            w.users[nick] = {"password": pw, "admin": "--admin" in argv}
            return self._send(200, {"rc": 0, "out": out + "User %s created\n" % nick})
        if argv[:2] == ["user", "set"] and "--admin" in argv:
            if argv[2] not in w.users:
                return self._send(200, {"rc": 1, "out": "No user %s\n" % argv[2]})
            w.users[argv[2]]["admin"] = True
            return self._send(200, {"rc": 0, "out": "Admin status of %s: true\n" % argv[2]})
        return self._send(200, {"rc": 1, "out": "unknown task\n"})


FAKE_CTL = r'''#!/usr/bin/env python3
import json, os, sys, urllib.request
req = urllib.request.Request(os.environ["FAKE_CTL_URL"], data=json.dumps(sys.argv[1:]).encode(), method="POST")
r = json.loads(urllib.request.urlopen(req, timeout=10).read())
sys.stdout.write(r["out"]); sys.exit(r["rc"])
'''


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def behave(root, script_path=None):
    src = open(script_path).read() if script_path else mint_source(root)
    if not src:
        fail("behave", "no mint.py in the akkoma-admin-token-script ConfigMap")
        return
    tmp = tempfile.mkdtemp(prefix="akkoma-admin-token.")
    try:
        mint = os.path.join(tmp, "mint.py")
        open(mint, "w").write(src)
        ctl = os.path.join(tmp, "pleroma_ctl")
        open(ctl, "w").write(FAKE_CTL)
        os.chmod(ctl, 0o755)
        vtok_file = os.path.join(tmp, "vault-token")

        def run(w, name, **over):
            Handler.world = w
            srv = Server(("127.0.0.1", 0), Handler)
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            base = "http://127.0.0.1:%d" % srv.server_address[1]
            open(vtok_file, "w").write(w.vault_token + "\n")
            env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "AKKOMA_URL": base,
                   "VAULT_ADDR": base, "VAULT_TOKEN_FILE": vtok_file,
                   "VAULT_CA_FILE": os.path.join(tmp, "no-ca.crt"),
                   "PLEROMA_CTL": ctl, "FAKE_CTL_URL": base + "/_ctl", "BOT_NICKNAME": "fedpolicybot"}
            env.update(over)
            try:
                p = subprocess.run([sys.executable, "-I", mint], env=env, capture_output=True,
                                   text=True, timeout=60)
            finally:
                srv.shutdown()
                srv.server_close()
            out = p.stdout + p.stderr
            hidden = [w.vault_token] + list(w.tokens) + [u["password"] for u in w.users.values()]
            hidden += [v for k, v in (w.vault or {}).items() if k in ("token", "bot_password")]
            clean = not any(h and h in out for h in hidden)
            check("no-leak", clean, "%s: no secret in the output" % name,
                  "%s: a secret reached the script's output (not shown here)" % name)
            return p.returncode, out

        def ctl_calls(w, verb):
            return [e for e in w.events if e[0] == "ctl" and e[1][:2] == ["user", verb]]

        # 1. first mint on a fresh mesh
        w = World()
        rc, out = run(w, "first mint")
        tok = (w.vault or {}).get("token")
        check("first", rc == 0 and tok in w.tokens and w.users.get("fedpolicybot", {}).get("admin"),
              "first mint: creates the admin bot, mints a token, stores it in Vault",
              "first mint: rc=%s vault doc has %d key(s), %d account(s)\n%s" % (rc, len(w.vault or {}), len(w.users), out[-600:]))
        writes = [i for i, e in enumerate(w.events) if e[0] == "vault-write" and "bot_password" in e[1]]
        news = [i for i, e in enumerate(w.events) if e[0] == "ctl" and e[1][:2] == ["user", "new"]]
        check("order", writes and news and writes[0] < news[0],
              "first mint: the bot's password is in Vault BEFORE the account is created",
              "first mint: the account was created before its password was stored (events %s)" % kinds(w))
        check("restart-note", "restart admin-bff" in out,
              "first mint: the last line tells the operator to restart admin-bff",
              "first mint: nothing says admin-bff must be restarted")

        # 2. re-run: nothing changes
        w.events.clear()
        apps = w.apps
        rc, out = run(w, "re-run")
        check("idempotent", rc == 0 and w.apps == apps and (w.vault or {}).get("token") == tok
              and not ctl_calls(w, "new") and not any(e[0] == "vault-write" for e in w.events),
              "re-run: a valid token is kept, no account, app or Vault write",
              "re-run: rc=%s apps %d->%d events=%s" % (rc, apps, w.apps, kinds(w)))

        # 3. revoked token: re-mint with the stored password, same account
        w.tokens.clear()
        w.events.clear()
        rc, out = run(w, "revoked")
        new = (w.vault or {}).get("token")
        check("revoked", rc == 0 and new and new != tok and new in w.tokens and not ctl_calls(w, "new"),
              "revoked token: a new token from the stored password, no new account",
              "revoked token: rc=%s events=%s\n%s" % (rc, kinds(w), out[-600:]))

        # 4. a person already owns the name, Vault has nothing: hands off
        w = World()
        w.users["fedpolicybot"] = {"password": "a-persons-password", "admin": False}
        rc, out = run(w, "name taken")
        check("taken", rc == 2 and not ctl_calls(w, "set") and not w.users["fedpolicybot"]["admin"]
              and w.apps == 0 and not (w.vault or {}).get("token"),
              "name taken, no password in Vault: stops, grants nothing, mints nothing",
              "name taken: rc=%s admin=%s events=%s" % (rc, w.users["fedpolicybot"]["admin"], kinds(w)))
        check("taken-msg", "does not take over" in out,
              "name taken: the stop line says why", "name taken: no reason given\n" + out[-400:])

        # 5. a stored password that does not sign in (a person took the name later)
        w = World()
        w.vault = {"bot_password": "stale-password-in-vault"}
        w.users["fedpolicybot"] = {"password": "a-persons-password", "admin": False}
        rc, out = run(w, "password mismatch")
        check("mismatch", rc == 2 and not ctl_calls(w, "set") and not w.users["fedpolicybot"]["admin"]
              and not (w.vault or {}).get("token"),
              "stored password does not sign in: stops without granting admin",
              "password mismatch: rc=%s events=%s" % (rc, kinds(w)))

        # 6. the bot lost its admin flag: restored, because the token proves ownership
        w = World()
        run(w, "setup")
        w.users["fedpolicybot"]["admin"] = False
        w.events.clear()
        rc, out = run(w, "lost admin")
        check("re-admin", rc == 0 and w.users["fedpolicybot"]["admin"] and len(ctl_calls(w, "set")) == 1
              and w.apps == 1,
              "lost admin flag: restored once with the existing token, no re-mint",
              "lost admin flag: rc=%s admin=%s events=%s" % (rc, w.users["fedpolicybot"]["admin"], kinds(w)))

        # 7. a token close to expiry is replaced
        w = World()
        w.expires_in = 3 * 86400
        run(w, "setup")
        old = w.vault["token"]
        rc, out = run(w, "near expiry")
        check("expiry", rc == 0 and w.vault["token"] != old and int(w.vault.get("expires_at") or 0) > time.time(),
              "a token within the renewal window is re-minted and its expiry recorded",
              "near expiry: rc=%s, the stored token did not change" % rc)

        # 8. no Vault token: mints nothing it could not store
        w = World()
        rc, out = run(w, "no vault token", VAULT_TOKEN_FILE=os.path.join(tmp, "absent"))
        check("no-vault-token", rc == 2 and w.apps == 0 and not w.users,
              "no Vault token: stops before creating anything",
              "no Vault token: rc=%s apps=%d accounts=%d" % (rc, w.apps, len(w.users)))

        # 9. https Vault and no CA: refuses, never unverified TLS
        w = World()
        rc, out = run(w, "no CA", VAULT_ADDR="https://127.0.0.1:1")
        check("no-ca", rc == 2 and "unverified TLS" in out and w.apps == 0,
              "https Vault without a CA: refuses to send the token",
              "no CA: rc=%s\n%s" % (rc, out[-400:]))

        # 10. Vault down: a retryable failure, nothing created
        w = World()
        w.vault_down = True
        rc, out = run(w, "vault down")
        check("vault-down", rc == 1 and w.apps == 0 and not w.users,
              "Vault answering 500: exit 1 (the Job retries), nothing created",
              "vault down: rc=%s apps=%d accounts=%d" % (rc, w.apps, len(w.users)))

        # 11. pleroma_ctl user new fails: its output (which names the password) is
        #     reported scrubbed, and the Job retries
        w = World()
        w.ctl_new_fails = True
        rc, out = run(w, "user new fails")
        check("ctl-fail", rc == 1 and "[redacted]" in out and not (w.vault or {}).get("token"),
              "pleroma_ctl user new failing: exit 1, its output reported with the password redacted",
              "user new fails: rc=%s\n%s" % (rc, out[-400:]))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("static", "behave"):
        print("usage: akkoma_admin_token_contract.py static|behave ROOT [SCRIPT]")
        return 2
    root = os.path.abspath(sys.argv[2])
    if sys.argv[1] == "static":
        static(root)
    else:
        behave(root, sys.argv[3] if len(sys.argv) > 3 else None)
    print("== %d failed" % len(FAILED))
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
