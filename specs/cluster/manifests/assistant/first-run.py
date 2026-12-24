"""The AI assistant's sign-in secrets, once per mesh.

Makes the three values at <mount>/<brand>/assistant-sso that are missing (a mesh provisioned before
this service existed has none), waits until the cluster has them and restarts user-bff, which reads
its two at start. On a new mesh they exist already, but user-bff started before this service brought
its copy, so the restart is needed there too. Run again it changes nothing. No secret is printed.
"""
import json
import os
import secrets
import ssl
import sys
import time
import urllib.error
import urllib.request

VAULT = "{}/v1/{}/data/{}/assistant-sso".format(
    os.environ.get("VAULT_ADDR", "https://vault.vault.svc.cluster.local:8200"),
    os.environ.get("VAULT_KV_MOUNT", "secret"), os.environ["VAULT_KV_BASE"])
KUBE = "https://kubernetes.default.svc"
SA = "/var/run/secrets/kubernetes.io/serviceaccount/"
KEYS = ("client_secret", "signing_key", "session_key")
NOTE = "platform.hugmesh.net/assistant-sso-version"
BACKEND, FRONTEND = os.environ["BACKEND_NAMESPACE"], os.environ["FRONTEND_NAMESPACE"]
USER_BFF = "/apis/apps/v1/namespaces/{}/deployments/{}".format(BACKEND, os.environ["DEPLOYMENT"])
COPIES = ["/apis/external-secrets.io/v1beta1/namespaces/{}/externalsecrets/{}".format(ns, name)
          for ns, name in ((BACKEND, "assistant-sso"), (FRONTEND, "assistant-app"))]


def say(text):
    print("assistant-first-run:", text, flush=True)


def read(path):
    with open(path) as f:
        return f.read().strip()


def call(url, ca, headers, method="GET", body=None):
    request = urllib.request.Request(url, method=method, headers=headers,
                                     data=json.dumps(body).encode() if body else None)
    with urllib.request.urlopen(request, timeout=30, context=ssl.create_default_context(cafile=ca)) as r:
        return json.load(r)


def vault(method="GET", body=None):
    return call(VAULT, "/secrets/vault-ca/ca.crt",
                {"X-Vault-Token": read("/secrets/vault/token"), "Content-Type": "application/json"}, method, body)


def kube(path, body=None):
    return call(KUBE + path, SA + "ca.crt",
                {"Authorization": "Bearer " + read(SA + "token"), "Content-Type": "application/merge-patch+json"},
                "PATCH" if body else "GET", body)


def complete_vault_entry():
    """The entry's version, after adding whatever is missing."""
    try:
        data = vault()["data"]
        doc, version = data["data"] or {}, data["metadata"]["version"]
    except urllib.error.HTTPError as e:
        if e.code != 404:  # 404: never written, or its last version deleted
            raise
        doc, version = {}, (((json.load(e).get("data") or {}).get("metadata")) or {}).get("version", 0)
    missing = [k for k in KEYS if not doc.get(k)]
    if not missing:
        return version
    doc.update({k: secrets.token_hex(32) for k in missing})
    # cas: fail instead of overwriting a change made meanwhile
    version = vault("POST", {"options": {"cas": version}, "data": doc})["data"]["version"]
    say("made " + ", ".join(missing))
    return version


def synced_at(path):
    status = kube(path).get("status") or {}
    ready = any(c["type"] == "Ready" and c["status"] == "True" for c in status.get("conditions") or [])
    return status.get("refreshTime") if ready else None


def main():
    version = str(complete_vault_entry())
    notes = kube(USER_BFF)["spec"]["template"]["metadata"].get("annotations") or {}
    if notes.get(NOTE) == version:
        return say("nothing to do")
    before = {path: synced_at(path) for path in COPIES}
    time.sleep(1)  # refreshTime counts whole seconds
    for path in COPIES:
        kube(path, {"metadata": {"annotations": {"force-sync": str(int(time.time()))}}})
    for path in COPIES:
        for _ in range(60):
            if synced_at(path) not in (None, before[path]):
                break
            time.sleep(2)
        else:
            raise RuntimeError("the cluster did not read the Vault entry: " + path.rsplit("/", 1)[1])
    kube(USER_BFF, {"spec": {"template": {"metadata": {"annotations": {NOTE: version}}}}})
    say("user-bff restarts with the sign-in secrets")


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError) as e:  # HTTPError is an OSError; its text is the status, no body
        say("failed, will try again: {}: {}".format(type(e).__name__, e))
        sys.exit(1)
