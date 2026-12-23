#!/usr/bin/env bash
# test-tube-content-volume.sh — /var/tube-content is a persistent, node-pinned volume
# (hugmesh-tube-bff-api#11), not the emptyDir that lost every downloaded video on a
# pod restart.
#
# Asserts, on the shipped tube manifests (and on the kustomize render when kustomize
# or kubectl is installed):
#   1) the tube Deployment's tube-content volume is a persistentVolumeClaim, not emptyDir;
#   2) that claim is defined under manifests/tube and listed in its kustomization, so it
#      is pruned together with the tube slug;
#   3) it uses a storage class the tree defines, and that class binds WaitForFirstConsumer
#      (so the PV is created on, and pinned to, the node the pod is scheduled on);
#   4) the Deployment requires the GPU worker, so that node is the GPU host;
#   5) tube-bff-api and tube-media both mount it at /var/tube-content.
#
# Offline; no cluster.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TUBE="${REPO}/specs/cluster/manifests/tube"
LP="${REPO}/specs/cluster/manifests/local-path"

P=0; F=0; S=0
ok(){   echo "  PASS $*"; P=$((P+1)); }
bad(){  echo "  FAIL $*"; F=$((F+1)); }
skip(){ echo "  SKIP $*"; S=$((S+1)); }

echo "== tube-content volume =="
command -v python3 >/dev/null 2>&1 || { echo "::error:: python3 required"; exit 1; }
python3 -c 'import yaml' 2>/dev/null || { echo "::error:: pyyaml required"; exit 1; }

check() {
  # $1 = label, $2.. = yaml files (or one rendered stream)
  local label="$1"; shift
  python3 - "${LP}" "$@" <<'PY'
import glob, os, sys, yaml
lp, files = sys.argv[1], sys.argv[2:]
docs = []
for f in files:
    docs += [d for d in yaml.safe_load_all(open(f, encoding="utf-8")) if d]
classes = {}
for f in glob.glob(os.path.join(lp, "*.yaml")):
    for d in yaml.safe_load_all(open(f, encoding="utf-8")):
        if d and d.get("kind") == "StorageClass":
            classes[d["metadata"]["name"]] = d
out = []
def chk(c, m): out.append(("PASS" if c else "FAIL", m))
dep = [d for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"] == "hugmesh-tube"]
chk(len(dep) == 1, "exactly one hugmesh-tube Deployment")
if len(dep) == 1:
    spec = dep[0]["spec"]["template"]["spec"]
    vols = {v["name"]: v for v in spec.get("volumes", [])}
    v = vols.get("tube-content", {})
    chk("emptyDir" not in v, "tube-content is not an emptyDir")
    claim = (v.get("persistentVolumeClaim") or {}).get("claimName")
    chk(bool(claim), "tube-content is a persistentVolumeClaim (claim %r)" % claim)
    pvcs = [d for d in docs if d.get("kind") == "PersistentVolumeClaim"
            and d["metadata"]["name"] == claim]
    chk(len(pvcs) == 1, "the claim %r is defined in the tube manifests" % claim)
    if pvcs:
        pvc = pvcs[0]
        chk(pvc["metadata"].get("namespace") == "hugmesh-tube", "the claim is in hugmesh-tube")
        sc = pvc["spec"].get("storageClassName")
        chk(sc in classes, "the claim's storage class %r is one the tree defines %s" % (sc, sorted(classes)))
        if sc in classes:
            chk(classes[sc].get("volumeBindingMode") == "WaitForFirstConsumer",
                "%s binds WaitForFirstConsumer (PV pinned to the pod's node)" % sc)
        chk(pvc["spec"].get("accessModes") == ["ReadWriteOnce"], "the claim is ReadWriteOnce")
    ns = spec.get("nodeSelector") or {}
    chk(ns.get("hugmesh.net/compute") == "gpu", "the Deployment requires the GPU worker")
    for name in ("tube-bff-api", "tube-media"):
        c = [c for c in spec["containers"] if c["name"] == name]
        mounts = {m["name"]: m["mountPath"] for m in (c[0].get("volumeMounts", []) if c else [])}
        chk(mounts.get("tube-content") == "/var/tube-content", "%s mounts it at /var/tube-content" % name)
for st, m in out:
    print(st, m)
PY
}

echo "-- source manifests --"
python3 - "${TUBE}/kustomization.yaml" <<'PY' && ok "pvc.yaml is a resource of manifests/tube (pruned with the tube slug)" || bad "pvc.yaml is not listed in manifests/tube/kustomization.yaml"
import sys, yaml
k = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
sys.exit(0 if "pvc.yaml" in (k.get("resources") or []) else 1)
PY
while read -r st msg; do
  [ -z "${st}" ] && continue
  if [ "${st}" = "PASS" ]; then ok "${msg}"; else bad "${msg}"; fi
done < <(check source "${TUBE}/deployment.yaml" "${TUBE}/pvc.yaml")

echo "-- kustomize render --"
RENDER="$(mktemp)"; trap 'rm -f "${RENDER}"' EXIT
if command -v kustomize >/dev/null 2>&1 && kustomize build "${TUBE}" >"${RENDER}" 2>/dev/null; then
  :
elif command -v kubectl >/dev/null 2>&1 && kubectl kustomize "${TUBE}" >"${RENDER}" 2>/dev/null; then
  :
else
  : >"${RENDER}"
fi
if [ -s "${RENDER}" ]; then
  while read -r st msg; do
    [ -z "${st}" ] && continue
    if [ "${st}" = "PASS" ]; then ok "render: ${msg}"; else bad "render: ${msg}"; fi
  done < <(check render "${RENDER}")
else
  skip "no kustomize/kubectl — the render leg did NOT run (the source leg above still did)"
fi

echo "── PASS=${P} FAIL=${F} SKIP=${S} ──"
[ "${F}" -eq 0 ]
