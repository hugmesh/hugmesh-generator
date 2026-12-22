"""kind-lean: let a one-node kind lane run lean. The manifests' HorizontalPodAutoscalers keep 2 replicas
of every API and UI for availability; on a single node that is pure memory cost, so each git-served
Application gets a kustomize patch setting minReplicas to 1 (the HPA still scales up under load).
Idempotent; run by bootstrap-kind.sh unless KIND_LEAN=0, or by hand: make kind-lean."""
import json, subprocess, sys
ctx = sys.argv[1] if len(sys.argv) > 1 else ""
K = ["kubectl"] + (["--context", ctx] if ctx else []) + ["-n", "devops"]
apps = json.loads(subprocess.check_output(K + ["get", "applications", "-o", "json"]))["items"]
OP = json.dumps([{"op": "replace", "path": "/spec/minReplicas", "value": 1}])
for a in apps:
    src = a["spec"].get("source", {})
    if "gitops-repo-server" not in src.get("repoURL", "") or "/manifests/" not in src.get("path", ""):
        continue
    kz = src.get("kustomize") or {}
    patches = list(kz.get("patches") or [])
    if any(p.get("target", {}).get("kind") == "HorizontalPodAutoscaler" for p in patches):
        continue
    patches.append({"target": {"kind": "HorizontalPodAutoscaler"}, "patch": OP})
    p = json.dumps({"spec": {"source": {"kustomize": {"patches": patches}}}})
    subprocess.check_call(K + ["patch", "application", a["metadata"]["name"], "--type", "merge", "-p", p],
                          stdout=subprocess.DEVNULL)
    print("lean:", a["metadata"]["name"])
