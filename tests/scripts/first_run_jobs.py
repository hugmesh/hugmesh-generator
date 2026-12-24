#!/usr/bin/env python3
"""The one-time setup jobs of the home and assistant services, against stand-ins (no cluster).

Proves: missing values are made and existing ones kept; the restart comes once, after the cluster has
the values; a second run changes nothing; a half-finished run is finished; a person's own Home
Assistant is left alone; the network rule, permissions and image pins fit the jobs.
"""
import asyncio
import contextlib
import importlib.util
import io
import os
import subprocess
import sys
import types
import urllib.error

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CLUSTER = os.path.join(ROOT, "specs/cluster/manifests")
os.environ.update(VAULT_KV_BASE="hugmesh", NAMESPACE="hugmesh-backend", BACKEND_NAMESPACE="hugmesh-backend",
                  FRONTEND_NAMESPACE="hugmesh-frontend", WAIT_SECONDS="0")
sys.dont_write_bytecode = True
failed = 0


def check(what, ok):
    global failed
    failed += not ok
    print("  {} {}".format("PASS" if ok else "FAIL", what))


def load(path, deployment):
    os.environ["DEPLOYMENT"] = deployment
    spec = importlib.util.spec_from_file_location(os.path.basename(path)[:-3].replace("-", "_"),
                                                  os.path.join(CLUSTER, path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def quiet(call):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        result = call()
    return result, out.getvalue()


class Cluster:
    """Vault, the ExternalSecrets and one Deployment, as the API servers answer."""

    def __init__(self, doc=None):
        self.doc, self.version = doc, 1 if doc else 0
        self.clock, self.synced, self.notes, self.log = 0, {}, {}, []

    def store(self, body):
        assert body["options"]["cas"] == self.version, "a blind write"
        self.doc, self.version = body["data"], self.version + 1
        self.log.append("vault")
        return {"data": {"version": self.version}}

    def object(self, path, body=None):
        name = path.rsplit("/", 1)[1]
        if "/externalsecrets/" in path:
            if body:
                self.clock += 1
                self.synced[name] = self.clock
                self.log.append("sync " + name)
            state = {"type": "Ready", "status": "True" if name in self.synced else "False"}
            return {"status": {"conditions": [state], "refreshTime": self.synced.get(name)}}
        if body:
            self.notes.update(body["spec"]["template"]["metadata"]["annotations"])
            self.log.append("restart " + name)
        return {"spec": {"template": {"metadata": {"annotations": dict(self.notes)}}}}


def assistant():
    print("== assistant")
    m = load("assistant/first-run.py", "hugmesh-user-bff-api")
    m.time.sleep = lambda _: None

    def run(c):
        def vault(method="GET", body=None):
            if method == "POST":
                return c.store(body)
            if c.doc is None:
                raise urllib.error.HTTPError("u", 404, "none", {}, io.BytesIO(b'{"errors":[]}'))
            return {"data": {"data": dict(c.doc), "metadata": {"version": c.version}}}
        m.vault, m.kube, c.log = vault, c.object, []
        return quiet(m.main)[1]

    c = Cluster()
    out = run(c)
    check("an empty entry gets three different values",
          sorted(c.doc) == sorted(m.KEYS) and len(set(c.doc.values())) == 3 and min(map(len, c.doc.values())) >= 32)
    check("user-bff restarts last, after both copies",
          c.log == ["vault", "sync assistant-sso", "sync assistant-app", "restart hugmesh-user-bff-api"])
    check("the log holds no value", not any(v in out for v in c.doc.values()))
    run(c)
    check("a second run changes nothing", c.log == [])
    c = Cluster({"client_secret": "a", "signing_key": "b"})
    run(c)
    check("a half-filled entry keeps what it has",
          c.doc["client_secret"] == "a" and c.doc["signing_key"] == "b" and c.doc["session_key"])
    c = Cluster(dict.fromkeys(m.KEYS, "x"))
    run(c)
    check("a new mesh (values already there) still gets its restart",
          "vault" not in c.log and c.log[-1:] == ["restart hugmesh-user-bff-api"])


def home():
    print("== home")
    if "aiohttp" not in sys.modules:
        try:
            import aiohttp  # noqa: F401
        except ImportError:  # only its error names are used here
            fake = types.ModuleType("aiohttp")
            fake.ClientError = fake.ClientResponseError = type("ClientError", (Exception,), {})
            sys.modules["aiohttp"] = fake
    m = load("home-bff-api/connect.py", "hugmesh-home-bff-api")

    class Session:
        def __init__(self, **_): pass
        async def __aenter__(self): return self
        async def __aexit__(self, *_): return False
    m.aiohttp = types.SimpleNamespace(ClientSession=Session, ClientTimeout=lambda **_: None,
                                      ClientError=OSError, ClientResponseError=OSError)

    async def nap(_): pass
    m.asyncio = types.SimpleNamespace(sleep=nap, run=asyncio.run, TimeoutError=asyncio.TimeoutError)

    class HomeAssistant:
        def __init__(self, owner=None):
            self.owner, self.tokens = owner, []

    def run(c, ha, crash_after_owner=False):
        c.log = []

        class Vault(m.Vault):
            def __init__(self, _): pass
            async def get(self): return dict(c.doc or {}), c.version
            async def merge(self, new):
                old, version = await self.get()
                return c.store({"options": {"cas": version}, "data": {**old, **new}})["data"]["version"]

        class Kube(m.Kube):
            def __init__(self, _):
                self.secret, self.deployment = "/externalsecrets/home-assistant-token", "/deployments/bff"
            async def call(self, _method, url, body=None): return c.object(url, body)

        async def steps(_): return {"user": bool(ha.owner)}
        async def accepted(_, token): return token in ha.tokens

        async def create(_, user, password):
            assert not ha.owner
            check("the login is in Vault before the account exists", (c.doc or {}).get("password") == password)
            ha.owner = (user, password)
            if crash_after_owner:
                raise RuntimeError("crash")
            return "code"

        async def sign_in(_, user, password): return "code" if ha.owner == (user, password) else None

        async def token(_, code, _steps):
            assert code == "code"
            ha.tokens.append("token-{}".format(len(ha.tokens)))
            return ha.tokens[-1]
        real = (m.Vault, m.Kube)
        m.steps_done, m.accepted, m.create_owner, m.sign_in, m.long_lived_token = steps, accepted, create, sign_in, token
        m.Vault, m.Kube = Vault, Kube
        try:
            return asyncio.run(m.main())
        finally:
            m.Vault, m.Kube = real

    c, ha = Cluster(), HomeAssistant()
    run(c, ha)
    check("a new Home Assistant is connected", c.doc["token"] in ha.tokens)
    check("the BFF restarts last, after the copy", c.log[-2:] == ["sync home-assistant-token", "restart bff"])
    run(c, ha)
    check("a second run changes nothing", c.log == [] and len(ha.tokens) == 1)
    ha.tokens.clear()
    run(c, ha)
    check("a token that stopped working is replaced", c.doc["token"] in ha.tokens and "restart bff" in c.log)

    c, ha = Cluster(), HomeAssistant()
    try:
        run(c, ha, crash_after_owner=True)
    except RuntimeError:
        pass
    run(c, ha)
    check("a run that died after making the account is finished", c.doc.get("token") in ha.tokens)

    c, ha = Cluster(), HomeAssistant(owner=("someone", "theirs"))
    check("a person's own Home Assistant is left alone", run(c, ha) == 0 and c.log == [] and c.doc is None)


def manifests():
    print("== manifests")

    def render(name):
        for tool in (["kustomize", "build"], ["kubectl", "kustomize"]):
            try:
                text = subprocess.run(tool + [os.path.join(CLUSTER, name)], check=True, capture_output=True).stdout
                return [d for d in yaml.safe_load_all(text) if d]
            except FileNotFoundError:
                continue
        return None

    def one(docs, kind, name):
        found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
        return found[0] if found else {}

    ha, bff, app = render("home"), render("home-bff-api"), render("assistant")
    if None in (ha, bff, app):
        print("  SKIP no kustomize here")
        return
    pod = lambda d: d["spec"]["template"]["spec"]  # noqa: E731
    connect, first = one(bff, "Job", "home-assistant-connect"), one(app, "Job", "assistant-first-run")
    check("the home job runs the very image Home Assistant runs",
          pod(connect)["containers"][0]["image"] == pod(one(ha, "Deployment", "hugmesh-home-assistant"))["containers"][0]["image"])
    sources = one(ha, "NetworkPolicy", "home-assistant")["spec"]["ingress"][0]["from"]
    labels = connect["spec"]["template"]["metadata"]["labels"]
    check("Home Assistant admits the job's pod, and every entry names a namespace and a pod",
          any(s["podSelector"]["matchLabels"].items() <= labels.items() for s in sources)
          and all(s.get("namespaceSelector") and s.get("podSelector") for s in sources))
    check("the assistant job does not wait for the app that waits for it",
          first["metadata"]["annotations"]["argocd.argoproj.io/hook"] == "Sync")
    for docs, name in ((bff, "home-assistant-connect"), (app, "assistant-first-run")):
        rules = [r for d in docs if d["kind"] == "Role" and d["metadata"]["name"] == name for r in d["rules"]]
        check(name + " may only read and patch named objects",
              bool(rules) and all(r.get("resourceNames") and set(r["verbs"]) == {"get", "patch"}
                                  and set(r["resources"]) <= {"externalsecrets", "deployments"} for r in rules))
    with open(os.path.join(CLUSTER, "admin-bff-api/deployment.yaml")) as f:
        docs = [d for d in yaml.safe_load_all(f) if d and d["kind"] == "Deployment"]
    env = {e["name"]: e for d in docs for c in pod(d)["containers"] for e in c.get("env", [])}
    ref = lambda n: env.get(n, {}).get("valueFrom", {}).get("secretKeyRef", {}).get("name")  # noqa: E731
    check("admin-bff may change roles, signed in as its own application",
          env.get("CASDOOR_ADMIN_ENABLED", {}).get("value") == "true"
          and ref("CASDOOR_ADMIN_CLIENT_ID") == ref("CASDOOR_ADMIN_CLIENT_SECRET") == "admin-bff-casdoor-client")


assistant()
home()
manifests()
print("== RESULT: {}".format("{} failed".format(failed) if failed else "all passed"))
sys.exit(1 if failed else 0)
