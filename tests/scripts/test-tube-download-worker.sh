#!/usr/bin/env bash
# test-tube-download-worker.sh — the LocalTube download worker's wiring agrees with
# itself across the three places it lives (hugmesh-tube-bff-api#7):
#   * manifests/tube/downloader-cronjob.yaml — the worker's job template (suspended;
#     hugmesh-actions starts Jobs from it);
#   * manifests/tube/deployment.yaml + worker-rbac.yaml — tube-bff-api, which checks the
#     worker's service-account token with TokenReview;
#   * manifests/hugmesh-apis — hugmesh-actions, whose TubeDownloadDispatchAction starts
#     the Jobs.
# Every check below is a value that, if it drifted on one side only, would leave the
# worker unable to log in, unable to start, or running on another node than its data.
#
# Offline; no cluster. Uses the kustomize render when kustomize/kubectl is installed,
# the source files otherwise.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
M="${REPO}/specs/cluster/manifests"

P=0; F=0
ok(){  echo "  PASS $*"; P=$((P+1)); }
bad(){ echo "  FAIL $*"; F=$((F+1)); }

echo "== tube download worker wiring =="
command -v python3 >/dev/null 2>&1 || { echo "::error:: python3 required"; exit 1; }
python3 -c 'import yaml' 2>/dev/null || { echo "::error:: pyyaml required"; exit 1; }

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
render() {  # $1 dir, $2 out
  if command -v kustomize >/dev/null 2>&1 && kustomize build "$1" >"$2" 2>/dev/null; then return 0; fi
  if command -v kubectl >/dev/null 2>&1 && kubectl kustomize "$1" >"$2" 2>/dev/null; then return 0; fi
  python3 - "$1" "$2" <<'PY'
import os, sys, yaml
d, out = sys.argv[1], sys.argv[2]
k = yaml.safe_load(open(os.path.join(d, "kustomization.yaml"), encoding="utf-8"))
with open(out, "w", encoding="utf-8") as o:
    for r in k.get("resources") or []:
        p = os.path.join(d, r)
        if os.path.isfile(p):
            o.write(open(p, encoding="utf-8").read() + "\n---\n")
PY
}
render "${M}/tube" "${WORK}/tube.yaml"
render "${M}/hugmesh-apis" "${WORK}/apis.yaml"

python3 - "${WORK}/tube.yaml" "${WORK}/apis.yaml" >"${WORK}/out.txt" 2>&1 <<'PY'
import sys, yaml
def load(p):
    return [d for d in yaml.safe_load_all(open(p, encoding="utf-8")) if d]
tube, apis = load(sys.argv[1]), load(sys.argv[2])
def one(docs, kind, name):
    m = [d for d in docs if d.get("kind") == kind and d["metadata"]["name"] == name]
    return m[0] if len(m) == 1 else None
res = []
def chk(c, msg): res.append(("PASS" if c else "FAIL", msg))
def env(container):
    return {e["name"]: e.get("value") for e in container.get("env", []) if "value" in e}

cj = one(tube, "CronJob", "tube-downloader")
dep = one(tube, "Deployment", "hugmesh-tube")
api = one(apis, "Deployment", "hugmesh-api")
chk(cj is not None, "CronJob tube-downloader is in manifests/tube")
chk(dep is not None and api is not None, "the tube and hugmesh-api Deployments render")
if not (cj and dep and api):
    for r in res: print(*r)
    sys.exit(0)

ns = cj["metadata"]["namespace"]
pod = cj["spec"]["jobTemplate"]["spec"]["template"]["spec"]
dpod = dep["spec"]["template"]["spec"]
bff = [c for c in dpod["containers"] if c["name"] == "tube-bff-api"][0]
benv = env(bff)
apod = api["spec"]["template"]["spec"]
aenv = env([c for c in apod["containers"] if c["name"] == "api"][0])

# 1) the template never runs by itself
chk(cj["spec"].get("suspend") is True, "the CronJob is suspended (hugmesh-actions starts the Jobs, not the CronJob)")

# 2) login: the worker's account and token audience are what tube-bff-api admits
sa = pod.get("serviceAccountName")
chk(sa == "tube-downloader" and one(tube, "ServiceAccount", sa) is not None,
    "the worker runs as the tube-downloader service account, which manifests/tube defines")
chk(pod.get("automountServiceAccountToken") is False, "the worker pod mounts no API-server token")
want = "system:serviceaccount:%s:%s" % (ns, sa)
allowed = [s.strip() for s in (benv.get("TUBE_WORKER_K8S_ALLOWED_SUBJECTS") or "").split(",") if s.strip()]
chk(allowed == [want], "tube-bff-api admits exactly %s (got %s)" % (want, allowed))
vols = {v["name"]: v for v in pod.get("volumes", [])}
tok = [s["serviceAccountToken"] for v in vols.values() for s in (v.get("projected") or {}).get("sources", [])
       if "serviceAccountToken" in s]
chk(len(tok) == 1 and tok[0].get("audience") == benv.get("TUBE_WORKER_K8S_AUDIENCE"),
    "the worker's projected token audience equals tube-bff-api's TUBE_WORKER_K8S_AUDIENCE (%s)"
    % benv.get("TUBE_WORKER_K8S_AUDIENCE"))
wc = pod["containers"][0]
wenv = env(wc)
mounts = {m["name"]: m["mountPath"] for m in wc.get("volumeMounts", [])}
tokvol = [n for n, v in vols.items() if any("serviceAccountToken" in s for s in (v.get("projected") or {}).get("sources", []))]
chk(bool(tokvol) and (wenv.get("TUBE_WORKER_TOKEN_FILE") or "").startswith(mounts.get(tokvol[0], "//") + "/"),
    "TUBE_WORKER_TOKEN_FILE points into the mounted projected token")
url = wenv.get("TUBE_BFF_URL") or ""
svc = one(tube, "Service", "hugmesh-tube-bff-api")
chk(svc is not None and url == "http://hugmesh-tube-bff-api.%s.svc.cluster.local:%s" % (ns, svc["spec"]["ports"][0]["port"]),
    "TUBE_BFF_URL is tube-bff-api's Service in this namespace (%s)" % url)

# 3) same data, same node, same SELinux category as the tube pod
dclaim = [v for v in dpod["volumes"] if v["name"] == "tube-content"][0].get("persistentVolumeClaim", {}).get("claimName")
wclaim = (vols.get("tube-content") or {}).get("persistentVolumeClaim", {}).get("claimName")
chk(wclaim and wclaim == dclaim, "the worker mounts the tube pod's tube-content claim (%s)" % wclaim)
chk(mounts.get("tube-content") == wenv.get("TUBE_CONTENT_ROOT") == "/var/tube-content",
    "the worker writes where it mounts the claim (/var/tube-content)")
chk((pod.get("nodeSelector") or {}).get("hugmesh.net/compute") == (dpod.get("nodeSelector") or {}).get("hugmesh.net/compute") == "gpu",
    "the worker and the tube pod both require the GPU worker")
chk((pod.get("securityContext") or {}).get("seLinuxOptions") == (dpod.get("securityContext") or {}).get("seLinuxOptions"),
    "the worker shares the tube pod's SELinux level (same files on the same volume)")

# 4) tube-bff-api may call TokenReview, with its own token and the cluster CA
bsa = dpod.get("serviceAccountName")
crb = [d for d in tube if d.get("kind") == "ClusterRoleBinding"
       and d["roleRef"]["name"] == "system:auth-delegator"
       and any(s.get("name") == bsa and s.get("namespace") == ns for s in d.get("subjects", []))]
chk(bsa and len(crb) == 1, "tube-bff-api's service account (%s) is bound to system:auth-delegator" % bsa)
bmounts = {m["name"]: m["mountPath"] for m in bff.get("volumeMounts", [])}
dvols = {v["name"]: v for v in dpod["volumes"]}
kube = [n for n, v in dvols.items() if any("serviceAccountToken" in s for s in (v.get("projected") or {}).get("sources", []))]
base = bmounts.get(kube[0]) if kube else None
chk(base is not None and benv.get("TUBE_WORKER_K8S_OWN_TOKEN_FILE") == base + "/token"
    and benv.get("TUBE_WORKER_K8S_CA_FILE") == base + "/ca.crt",
    "tube-bff-api's own token and CA files are the mounted projected volume")

# 5) hugmesh-actions may start the Jobs, and nothing more, in this namespace only
role = one(tube, "Role", "tube-download-dispatch")
rb = one(tube, "RoleBinding", "tube-download-dispatch")
asa = apod.get("serviceAccountName")
chk(role is not None and sorted((r["resources"][0], tuple(r.get("resourceNames", [])), tuple(sorted(r["verbs"])))
                                for r in role["rules"]) ==
    [("cronjobs", ("tube-downloader",), ("get",)), ("jobs", (), ("create", "list"))],
    "the dispatch Role is get cronjob/tube-downloader + list/create jobs, nothing else")
chk(rb is not None and rb["roleRef"]["name"] == "tube-download-dispatch"
    and rb.get("subjects") == [{"kind": "ServiceAccount", "name": asa, "namespace": api["metadata"]["namespace"]}],
    "the RoleBinding names hugmesh-api's own service account (%s) and no one else" % asa)
chk(asa and asa != "default" and one(apis, "ServiceAccount", asa) is not None,
    "hugmesh-api runs as its own service account, defined in manifests/hugmesh-apis")
chk(aenv.get("TUBE_DOWNLOADS_NAMESPACE") == ns and aenv.get("TUBE_DOWNLOADS_TEMPLATE_CRONJOB") == cj["metadata"]["name"],
    "hugmesh-actions looks for the template where it is (%s/%s)" % (ns, cj["metadata"]["name"]))
amounts = {m["name"]: m["mountPath"] for c in apod["containers"] if c["name"] == "api" for m in c.get("volumeMounts", [])}
avols = {v["name"]: v for v in apod["volumes"]}
akube = [n for n, v in avols.items() if any("serviceAccountToken" in s for s in (v.get("projected") or {}).get("sources", []))]
abase = amounts.get(akube[0]) if akube else None
chk(abase is not None and aenv.get("TUBE_DOWNLOADS_TOKEN_FILE") == abase + "/token"
    and aenv.get("TUBE_DOWNLOADS_CA_FILE") == abase + "/ca.crt",
    "hugmesh-actions' token and CA files are its mounted projected volume")

# 6) the two switches go together
chk(aenv.get("TUBE_DOWNLOADS_ENABLED") == benv.get("TUBE_WORKER_K8S_ENABLED"),
    "TUBE_DOWNLOADS_ENABLED (%s) and TUBE_WORKER_K8S_ENABLED (%s) are flipped together"
    % (aenv.get("TUBE_DOWNLOADS_ENABLED"), benv.get("TUBE_WORKER_K8S_ENABLED")))

for r in res: print(*r)
PY
while read -r st msg; do
  [ -z "${st}" ] && continue
  if [ "${st}" = "PASS" ]; then ok "${msg}"; else bad "${msg}"; fi
done <"${WORK}/out.txt"
grep -v '^PASS \|^FAIL ' "${WORK}/out.txt" | head -20

echo "── PASS=${P} FAIL=${F} ──"
[ "${F}" -eq 0 ] && [ "${P}" -gt 0 ]
