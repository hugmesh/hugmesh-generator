#!/usr/bin/env bash
# test-mesh-extension-pool.sh — admins add mesh-extension nodes to the AI stack's pools
# (scripts/extension-pool.sh), and the cluster side agrees with it (the agent-GPU pool
# DaemonSet, the AI tasks' affinity, the RBAC).
#
# OFFLINE: bash + python3 with PyYAML. kubectl is a stub holding node labels in files.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
POOL="${REPO}/scripts/extension-pool.sh"
M="${REPO}/specs/cluster/manifests"
python3 -c 'import yaml' 2>/dev/null || { echo "  FAIL python3 with PyYAML is required (refusing to skip)"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

# kubectl stub: each node is one JSON file of labels; records every call
cat > "${WORK}/kubectl" <<'SH'
#!/bin/sh
echo "$*" >> "${KLOG}"
case "$1" in
  auth) [ "${CAN:-yes}" = yes ] && echo yes || echo no; exit 0 ;;
  get) f="${NODES}/$3.json"; [ -f "$f" ] || exit 1
       [ "${4:-}" = -o ] && [ "${5:-}" = json ] && python3 -c 'import json,sys; print(json.dumps({"metadata": {"labels": json.load(open(sys.argv[1]))}}))' "$f"
       exit 0 ;;
  label) python3 - "${NODES}/$3.json" "$4" <<'PY'
import json, sys
f, kv = sys.argv[1], sys.argv[2]
d = json.load(open(f))
if kv.endswith("-"): d.pop(kv[:-1], None)
else: k, v = kv.split("=", 1); d[k] = v
json.dump(d, open(f, "w"))
PY
  ;;
  -n) echo "$*" >> "${KLOG}.deletes" ;;
esac
SH
chmod +x "${WORK}/kubectl"
export KUBECTL="${WORK}/kubectl" KLOG="${WORK}/k.log" NODES="${WORK}/nodes"
node() { local n="$1"; shift; mkdir -p "${NODES}"; python3 -c 'import json,sys; json.dump(dict(a.split("=",1) for a in sys.argv[2:]), open(sys.argv[1],"w"))' "${NODES}/${n}.json" "$@"; }
label() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],""))' "${NODES}/$1.json" "$2" 2>/dev/null; }
run() { local s="$1"; shift; : > "${KLOG}"; rm -f "${KLOG}.deletes"; bash "${s}" "$@" > "${WORK}/out" 2>&1; RC=$?; }
AGP="node-restriction.kubernetes.io/hugmesh-pool-agent-gpu"
TASK="node-restriction.kubernetes.io/hugmesh-ai-task-edge-ai-analysis"

suite() {
  local s="$1"
  rm -rf "${NODES}"
  node desk-ai hugmesh.net/extension=true hugmesh.net/edge-ai=true
  node desk-plain hugmesh.net/extension=true
  node pki-1 hugmesh.net/pki=true
  run "${s}" add desk-ai agent-gpu
  [ "${RC}" -eq 0 ] && [ "$(label desk-ai "${AGP}")" = true ] && ok "an edge-AI extension node joins the agents' GPU pool" || bad "add agent-gpu: rc=${RC} $(cat "${WORK}/out")"
  run "${s}" add desk-plain agent-gpu
  [ "${RC}" -ne 0 ] && [ -z "$(label desk-plain "${AGP}")" ] && grep -q 'no edge AI' "${WORK}/out" && ok "a node without edge AI cannot join the GPU pool" || bad "plain into gpu pool: rc=${RC}"
  run "${s}" add pki-1 ai-task:edge-ai-analysis
  [ "${RC}" -ne 0 ] && [ -z "$(label pki-1 "${TASK}")" ] && ok "a node that is not an extension node is never pooled" || bad "pooled a pki node"
  run "${s}" add desk-plain ai-task:edge-ai-analysis
  [ "${RC}" -eq 0 ] && [ "$(label desk-plain "${TASK}")" = true ] && ok "a joined desktop joins an AI task" || bad "add task: rc=${RC}"
  run "${s}" add desk-plain ai-task:crypto-miner
  [ "${RC}" -ne 0 ] && grep -q 'not an AI task' "${WORK}/out" && ok "an unknown task is refused" || bad "unknown task"
  CAN=no run "${s}" add desk-ai ai-task:edge-ai-tts
  [ "${RC}" -ne 0 ] && [ -z "$(label desk-ai node-restriction.kubernetes.io/hugmesh-ai-task-edge-ai-tts)" ] && grep -q 'may not change node labels' "${WORK}/out" \
    && ok "without the pool role nothing is changed" || bad "no rbac: rc=${RC}"
  run "${s}" remove desk-plain ai-task:edge-ai-analysis
  [ "${RC}" -eq 0 ] && [ -z "$(label desk-plain "${TASK}")" ] && grep -q 'app=hugmesh-edge-ai-analysis' "${KLOG}.deletes" 2>/dev/null && grep -q 'spec.nodeName=desk-plain' "${KLOG}.deletes" \
    && ok "leaving a task removes the label and the task's pods still on that node" || bad "remove task: rc=${RC} $(cat "${KLOG}.deletes" 2>/dev/null)"
  run "${s}" remove desk-ai agent-gpu
  [ "${RC}" -eq 0 ] && [ -z "$(label desk-ai "${AGP}")" ] && ok "a node leaves the GPU pool (its proxy goes with the label)" || bad "remove gpu"
}

echo "== mesh-extension pools =="
suite "${POOL}"

echo "-- the cluster side agrees --"
python3 - "${M}" "${POOL}" <<'PY' > "${WORK}/agree.out" 2>&1
import re, sys, yaml
m, pool = sys.argv[1], sys.argv[2]
tasks = re.search(r"AI_TASKS=\(([^)]*)\)", open(pool, encoding="utf-8").read()).group(1).split()
def docs(path): return [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d]
for t in tasks:
    dep = [d for d in docs("%s/%s/deployment.yaml" % (m, t)) if d["kind"] == "Deployment"][0]["spec"]["template"]["spec"]
    tol = any(x.get("key") == "hugmesh.net/extension" and x.get("effect") == "NoSchedule" for x in dep.get("tolerations", []))
    terms = dep["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
    keys = [e["key"] for term in terms for e in term["matchExpressions"]]
    want = "node-restriction.kubernetes.io/hugmesh-ai-task-" + t
    print(("PASS" if tol and want in keys and "hugmesh.net/extension" in keys else "FAIL") + " task %s: toleration + its pool term" % t)
agp = docs("%s/edge-ai/agent-gpu-pool.yaml" % m)
ds = [d for d in agp if d["kind"] == "DaemonSet"][0]["spec"]["template"]["spec"]
sel = ds["nodeSelector"]
print(("PASS" if sel.get("node-restriction.kubernetes.io/hugmesh-pool-agent-gpu") == "true" and sel.get("hugmesh.net/edge-ai") == "true" else "FAIL") + " the GPU-pool proxy runs only on pooled edge-AI nodes")
print(("PASS" if ds["volumes"][1]["hostPath"]["path"] == "/run/hugmesh/pool-tls" else "FAIL") + " the proxy reads the TLS copy the node stages")
conf = [d for d in agp if d["kind"] == "ConfigMap"][0]["data"]["ollama-mtls.conf.template"]
print(("PASS" if "ssl_verify_client       on;" in conf and "TLSv1.3" in conf else "FAIL") + " the proxy requires a client certificate (mTLS)")
svc = [d for d in agp if d["kind"] == "Service"][0]["metadata"]
print(("PASS" if "%s.%s.svc" % (svc["name"], svc["namespace"]) == "hugmesh-agent-gpu-pool.hugmesh-inference.svc" else "FAIL") + " the pool Service is the name the node certificate carries")
lib = open(m + "/../../../clients/docker-mesh-extension/lib/keys-bundle.sh", encoding="utf-8").read()
print(("PASS" if 'HM_POOL_SERVICE="hugmesh-agent-gpu-pool.hugmesh-inference.svc"' in lib else "FAIL") + " keys-bundle.sh names the same Service")
rb = docs("%s/edge-ai/extension-pools-rbac.yaml" % m)
rules = [d for d in rb if d["kind"] == "ClusterRole"][0]["rules"]
nodes = [r for r in rules if "nodes" in r["resources"]][0]["verbs"]
print(("PASS" if "patch" in nodes and "delete" not in nodes and "create" not in nodes else "FAIL") + " the pool role may label nodes but not create or delete them")
PY
while IFS= read -r l; do case "${l}" in PASS*) ok "${l#PASS }";; FAIL*) bad "${l#FAIL }";; *) bad "agree: ${l}";; esac; done < "${WORK}/agree.out"

echo "-- negative controls --"
control() {
  local label="$1" mm="${WORK}/pool-${1}.sh"
  python3 - "${POOL}" "${mm}" "$2" "$3" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src, encoding="utf-8").read()
if old not in s: sys.exit(1)
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
  local p0="${P}" f0="${F}"; suite "${mm}" > "${WORK}/mut.out" 2>&1
  local reds; reds="$(grep -c '  FAIL ' "${WORK}/mut.out")"; P="${p0}"; F="${f0}"
  [ "${reds}" -gt 0 ] && ok "CONTROL ${label}: caught (${reds} red)" || bad "CONTROL ${label}: SURVIVED"
}
control any-node '[ "$(node_label "${node}" hugmesh.net/extension)" = true ] \' 'true \'
control no-rbac-check 'can patch nodes || die' 'true || die'
control no-pod-cleanup '    "${KUBECTL}" -n "${NS}" delete pod' '    : "${KUBECTL}" -n "${NS}" delete pod'

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
