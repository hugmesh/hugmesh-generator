"""Connect the home BFF to Home Assistant, once per mesh.

A new Home Assistant has no account. This makes the first one (the owner), asks Home Assistant for a
long-lived token, writes both to Vault at <mount>/<brand>/home-assistant, waits until the cluster has
the token and restarts the BFF. Run again it changes nothing while the token works.

The password goes to Vault BEFORE the account is made, so a crash in between leaves an account the
next run can sign in to. An owner that Vault has no password for was made by a person: the job says so
and ends, and scripts/home-assistant-connect.sh takes a token from that person. No secret is printed.
"""
import asyncio
import json
import os
import secrets
import ssl
import sys
import time

import aiohttp

HA = os.environ.get("HOME_ASSISTANT_URL", "http://home-assistant.hugmesh-home.svc.cluster.local:8123")
CLIENT = HA + "/"
VAULT = "{}/v1/{}/data/{}/home-assistant".format(
    os.environ.get("VAULT_ADDR", "https://vault.vault.svc.cluster.local:8200"),
    os.environ.get("VAULT_KV_MOUNT", "secret"), os.environ["VAULT_KV_BASE"])
KUBE = "https://kubernetes.default.svc"
SA = "/var/run/secrets/kubernetes.io/serviceaccount/"
NS = os.environ["NAMESPACE"]
EXTERNAL_SECRET = "home-assistant-token"
DEPLOYMENT = os.environ["DEPLOYMENT"]
NOTE = "platform.hugmesh.net/home-assistant-version"
WAIT = int(os.environ.get("WAIT_SECONDS", "2700"))  # the first image pull is slow


def say(text):
    print("home-assistant-connect:", text, flush=True)


def read(path):
    with open(path) as f:
        return f.read().strip()


class Vault:
    def __init__(self, http):
        self.http = http
        self.tls = ssl.create_default_context(cafile="/secrets/vault-ca/ca.crt")
        self.headers = {"X-Vault-Token": read("/secrets/vault/token")}

    async def get(self):
        async with self.http.get(VAULT, headers=self.headers, ssl=self.tls) as r:
            if r.status == 404:  # never written, or its last version deleted
                body = await r.json()
                meta = ((body.get("data") or {}).get("metadata")) or {}
                return {}, meta.get("version", 0)
            r.raise_for_status()
            data = (await r.json())["data"]
            return data["data"] or {}, data["metadata"]["version"]

    async def merge(self, new):
        """Adds keys; fails instead of overwriting a change made meanwhile."""
        old, version = await self.get()
        async with self.http.post(VAULT, headers=self.headers, ssl=self.tls, json={
                "options": {"cas": version}, "data": {**old, **new}}) as r:
            r.raise_for_status()
            return (await r.json())["data"]["version"]


class Kube:
    def __init__(self, http):
        self.http = http
        self.tls = ssl.create_default_context(cafile=SA + "ca.crt")
        self.secret = "{}/apis/external-secrets.io/v1beta1/namespaces/{}/externalsecrets/{}".format(
            KUBE, NS, EXTERNAL_SECRET)
        self.deployment = "{}/apis/apps/v1/namespaces/{}/deployments/{}".format(KUBE, NS, DEPLOYMENT)

    async def call(self, method, url, body=None):
        headers = {"Authorization": "Bearer " + read(SA + "token"),
                   "Content-Type": "application/merge-patch+json"}
        async with self.http.request(method, url, headers=headers, ssl=self.tls,
                                     data=json.dumps(body) if body else None) as r:
            r.raise_for_status()
            return await r.json()

    async def synced_at(self):
        status = (await self.call("GET", self.secret)).get("status") or {}
        ready = any(c["type"] == "Ready" and c["status"] == "True" for c in status.get("conditions") or [])
        return status.get("refreshTime") if ready else None

    async def deliver(self, version):
        """Version `version` of the Vault entry reaches the BFF. Nothing happens when it already has."""
        have = (await self.call("GET", self.deployment))["spec"]["template"]["metadata"].get("annotations") or {}
        if have.get(NOTE) == str(version):
            return False
        before = await self.synced_at()
        await asyncio.sleep(1)  # refreshTime counts whole seconds
        await self.call("PATCH", self.secret, {"metadata": {"annotations": {"force-sync": str(int(time.time()))}}})
        for _ in range(60):
            now = await self.synced_at()
            if now and now != before:
                break
            await asyncio.sleep(2)
        else:
            raise RuntimeError("the cluster did not read the new Vault entry")
        await self.call("PATCH", self.deployment, {"spec": {"template": {"metadata": {"annotations": {
            NOTE: str(version)}}}}})
        return True


async def steps_done(http):
    deadline = time.monotonic() + WAIT
    while True:
        try:
            async with http.get(HA + "/api/onboarding") as r:
                if r.status == 200:
                    return {s["step"]: s["done"] for s in await r.json()}
                if r.status == 404:  # Home Assistant drops this route once every step is done
                    return {}
        except (aiohttp.ClientError, asyncio.TimeoutError):
            pass
        if time.monotonic() > deadline:
            raise RuntimeError("Home Assistant did not answer")
        await asyncio.sleep(10)


async def accepted(http, token):
    """True when the token is an administrator's: rooms are read through an administrator-only call."""
    async with http.post(HA + "/api/template", json={"template": "{{ areas() | count }}"},
                         headers={"Authorization": "Bearer " + token}) as r:
        if r.status in (200, 401, 403):
            return r.status == 200
        raise RuntimeError("Home Assistant answered {} to the token check".format(r.status))


async def create_owner(http, username, password):
    async with http.post(HA + "/api/onboarding/users", json={
            "client_id": CLIENT, "name": "Mesh owner", "username": username,
            "password": password, "language": "en"}) as r:
        r.raise_for_status()
        return (await r.json())["auth_code"]


async def sign_in(http, username, password):
    """An authorization code, or None when Home Assistant refuses this login."""
    async with http.post(HA + "/auth/login_flow", json={
            "client_id": CLIENT, "redirect_uri": CLIENT, "handler": ["homeassistant", None]}) as r:
        r.raise_for_status()
        flow = (await r.json())["flow_id"]
    async with http.post(HA + "/auth/login_flow/" + flow, json={
            "client_id": CLIENT, "username": username, "password": password}) as r:
        r.raise_for_status()
        answer = await r.json()
    return answer["result"] if answer.get("type") == "create_entry" else None


async def long_lived_token(http, code, steps):
    async with http.post(HA + "/auth/token", data={
            "client_id": CLIENT, "grant_type": "authorization_code", "code": code}) as r:
        r.raise_for_status()
        access = (await r.json())["access_token"]
    for step, body in (("core_config", {}), ("analytics", {}),
                       ("integration", {"client_id": CLIENT, "redirect_uri": CLIENT})):
        if steps.get(step, True):
            continue
        async with http.post(HA + "/api/onboarding/" + step, json=body,
                             headers={"Authorization": "Bearer " + access}) as r:
            if r.status >= 400:
                say("onboarding step {} answered {}".format(step, r.status))
    async with http.ws_connect(HA + "/api/websocket") as ws:
        await ws.receive_json()
        await ws.send_json({"type": "auth", "access_token": access})
        if (await ws.receive_json())["type"] != "auth_ok":
            raise RuntimeError("Home Assistant refused its own sign-in")
        # Home Assistant refuses a second token of the same name
        await ws.send_json({"id": 1, "type": "auth/long_lived_access_token", "lifespan": 3650,
                            "client_name": "home-bff " + time.strftime("%Y-%m-%d %H:%M:%S")})
        answer = await ws.receive_json()
    if not answer.get("success"):
        raise RuntimeError("Home Assistant did not make a token")
    return answer["result"]


async def main():
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=60)) as http:
        vault, kube = Vault(http), Kube(http)
        steps = await steps_done(http)
        doc, version = await vault.get()
        if not (doc.get("token") and await accepted(http, doc["token"])):
            if steps.get("user", True):
                if not doc.get("password"):
                    say("Home Assistant already has an owner that Vault does not know. "
                        "Run scripts/home-assistant-connect.sh and paste a token of that account.")
                    return 0
                code = await sign_in(http, doc["username"], doc["password"])
                if not code:
                    say("Home Assistant refuses the login in Vault. "
                        "Run scripts/home-assistant-connect.sh and paste a token.")
                    return 0
            else:
                if not doc.get("password"):
                    doc = {"username": "hugmesh-owner", "password": secrets.token_urlsafe(24)}
                    await vault.merge(doc)
                code = await create_owner(http, doc["username"], doc["password"])
                say("made the owner account; its login is in Vault")
            version = await vault.merge({"token": await long_lived_token(http, code, steps)})
            say("stored a new token")
        say("the home BFF restarts with the token" if await kube.deliver(version) else "nothing to do")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(asyncio.run(main()))
    except (aiohttp.ClientResponseError, aiohttp.ClientError, asyncio.TimeoutError, RuntimeError, OSError) as e:
        # a response error's text holds the URL and status, never a header or body
        say("failed, will try again: {}: {}".format(type(e).__name__, e))
        sys.exit(1)
