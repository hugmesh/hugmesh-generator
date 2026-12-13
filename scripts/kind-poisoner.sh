#!/usr/bin/env bash
# kind-poisoner.sh — run the AI MEDIA CLOAK on the kind lane, CPU-only.
#
#   bash scripts/kind-poisoner.sh up       deploy the worker and turn the BFF flag on (idempotent)
#   bash scripts/kind-poisoner.sh down     remove the worker and turn the BFF flag off
#   bash scripts/kind-poisoner.sh status   read-only; non-zero unless the capability probe says available
#   bash scripts/kind-poisoner.sh render   print the kind-adapted manifests (offline; touches nothing)
#
# WHY A SCRIPT. The cloak control stays greyed unless BOTH halves exist (see the
# media-poisoner worker README): the worker, and the user-bff's
# MEDIA_POISONING_ENABLED flag, which ships dark. The cluster Application
# (specs/cluster/apps/51-media-poisoner.yaml) is manual-sync and its Deployment is written
# for a production GPU node: nodeSelector hugmesh.net/compute=gpu, worker-terminated mTLS
# from an ESO secret, and a registry image. None of that exists on a kind node, so the
# Application can never go Ready there and the control read "unavailable" (operator report
# 2026-12-10). This applies the SAME manifests, rendered by kustomize, with exactly three
# kind-only changes:
#   * the image is built from specs/cluster/manifests/media-poisoner/worker and `kind load`ed
#     (kind has no registry; the rendered image reference is used as the tag);
#   * the worker's POISON_TLS_* are dropped and the pki mount removed: the user-bff's
#     MEDIA_POISONING_WORKER_URL is plain http://, so a mutual-TLS worker could never be
#     reached from it. In-cluster ClusterIP only. /health reports transport "plaintext";
#   * POISON_BACKEND=cpu, and the kind node is labelled hugmesh.net/compute=gpu when no node
#     carries it, so the unchanged nodeSelector can schedule. The lean image has no torch, so
#     this is the reduced-strength tier and /health says backend "cpu": the label is a
#     scheduling hook, not a claim about the hardware.
# The BFF flag is set with `kubectl set env`. If ArgoCD self-heals the user-bff Application
# the flag reverts: run `up` again (it is idempotent) or set the flag in the Application.
#
# Environment: KIND_CONTEXT (default kind-hugmesh-local), KIND_CLUSTER_NAME (default
# hugmesh-local), BUILD_NETWORK (default host: docker builds stall on MTU otherwise),
# POISONER_FALLBACK_MODE (default light: with a CPU worker present there is a tier to fall
# back TO; `skip` would forward the image uncloaked). It never creates or deletes the
# cluster and never runs sudo.
set -euo pipefail

CTX="${KIND_CONTEXT:-kind-hugmesh-local}"
CLUSTER="${KIND_CLUSTER_NAME:-hugmesh-local}"
NS=hugmesh-backend
BFF_DEPLOY="${POISONER_BFF_DEPLOY:-}"
FALLBACK="${POISONER_FALLBACK_MODE:-light}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="${REPO_ROOT}/specs/cluster/manifests/media-poisoner"
TMPD="${TMPDIR:-${HOME}/.hugmesh-wt-sonnet/tmp}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'kind-poisoner: %s\n' "$*" >&2; exit 1; }
kc() { kubectl --context "${CTX}" "$@"; }

preflight() {
  local t; for t in kubectl python3 docker kind; do command -v "$t" >/dev/null || die "needs ${t}"; done
  python3 -c 'import yaml' 2>/dev/null || die "needs python3 PyYAML"
  kc get --raw /readyz >/dev/null 2>&1 || die "kubectl context ${CTX} does not answer — run 'make kind-up' first"
  if [ -z "${BFF_DEPLOY}" ]; then
    # The user-bff Deployment's name carries the brand (<brand>-user-bff-api), so find it.
    BFF_DEPLOY="$(kc -n "${NS}" get deploy -o name 2>/dev/null | sed 's|.*/||' | grep -E 'user-bff-api$' | head -1 || true)"
  fi
  [ -n "${BFF_DEPLOY}" ] || die "no *-user-bff-api Deployment in ${NS} (set POISONER_BFF_DEPLOY=)"
}

render() { # -> stdout: the kind-adapted manifests; $1 = the image reference they use
  kubectl kustomize "${MANIFEST}" | python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d.get("kind") != "Deployment":
        continue
    s = d["spec"]["template"]["spec"]
    s.pop("imagePullSecrets", None)
    for c in s.get("initContainers", []) + s["containers"]:
        c["imagePullPolicy"] = "IfNotPresent"
    for c in s["containers"]:
        c["env"] = [e for e in c.get("env", []) if not e["name"].startswith("POISON_TLS_")]
        c["env"].append({"name": "POISON_BACKEND", "value": "cpu"})
        c["volumeMounts"] = [m for m in c.get("volumeMounts", []) if m["name"] != "pki"]
    s["volumes"] = [v for v in s.get("volumes", []) if v["name"] != "pki"]
yaml.safe_dump_all(docs, sys.stdout)
'
}

image_ref() {
  kubectl kustomize "${MANIFEST}" | python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Deployment":
        print([c["image"] for c in d["spec"]["template"]["spec"]["containers"]][0]); break
'
}

capability() { # one probe from INSIDE the cluster: the worker's own /health
  kc -n "${NS}" exec deploy/hugmesh-media-poisoner -- python -c \
    "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/health',timeout=5).read().decode())" 2>/dev/null
}

cmd_up() {
  preflight
  local img node
  img="$(image_ref)"; [ -n "${img}" ] || die "could not read the worker image from ${MANIFEST}"
  if ! kc get nodes -l hugmesh.net/compute=gpu -o name 2>/dev/null | grep . >/dev/null; then
    node="$(kc get nodes -o name | head -1)"
    kc label "${node}" hugmesh.net/compute=gpu --overwrite >/dev/null
    log "labelled ${node} hugmesh.net/compute=gpu (scheduling hook; the worker still runs on CPU)"
  fi
  if ! docker image inspect "${img}" >/dev/null 2>&1; then
    log "building ${img} from the worker source"
    docker build --network "${BUILD_NETWORK:-host}" -q -t "${img}" "${MANIFEST}/worker" >/dev/null
  fi
  log "loading ${img} into kind cluster ${CLUSTER}"
  kind load docker-image "${img}" --name "${CLUSTER}" >/dev/null
  render | kc apply -f - >/dev/null
  kc -n "${NS}" rollout status deploy/hugmesh-media-poisoner --timeout=240s >/dev/null \
    || die "the worker did not become Ready (kubectl --context ${CTX} -n ${NS} describe pod -l app=hugmesh-media-poisoner)"
  kc -n "${NS}" set env "deploy/${BFF_DEPLOY}" MEDIA_POISONING_ENABLED=true \
    "MEDIA_POISONING_FALLBACK_MODE=${FALLBACK}" >/dev/null
  kc -n "${NS}" rollout status "deploy/${BFF_DEPLOY}" --timeout=300s >/dev/null || die "${BFF_DEPLOY} did not roll out"
  local h; h="$(capability)" || die "the worker does not answer /health"
  printf '%s\n' "${h}" | grep '"available": *true' >/dev/null || die "the worker answers but is not available: ${h}"
  log "AI cloak up: ${h}"
}

cmd_down() {
  preflight
  kc -n "${NS}" set env "deploy/${BFF_DEPLOY}" MEDIA_POISONING_ENABLED=false >/dev/null
  render | kc delete --ignore-not-found -f - >/dev/null
  log "AI cloak removed (the node label is left; it is harmless)"
}

cmd_status() {
  preflight
  local flag h
  flag="$(kc -n "${NS}" get "deploy/${BFF_DEPLOY}" -o json | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(next((e.get("value","") for e in d["spec"]["template"]["spec"]["containers"][0].get("env", []) if e["name"] == "MEDIA_POISONING_ENABLED"), "unset"))')"
  echo "user-bff MEDIA_POISONING_ENABLED=${flag}"
  h="$(capability)" || { echo "worker: not answering"; exit 1; }
  echo "worker: ${h}"
  [ "${flag}" = true ] && printf '%s\n' "${h}" | grep '"available": *true' >/dev/null
}

case "${1:-}" in
  up) cmd_up ;;
  down) cmd_down ;;
  status) cmd_status ;;
  render) render ;;
  *) die "usage: kind-poisoner.sh up|down|status|render" ;;
esac
