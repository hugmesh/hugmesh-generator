#!/usr/bin/env bash
# kind-anubis.sh — put the Anubis proof-of-work gate in front of the kind lane's per-domain door.
#
#   bash scripts/kind-anubis.sh up       apply Anubis, send every domain Ingress through it
#   bash scripts/kind-anubis.sh down     send the Ingresses back to the look door, remove Anubis
#   bash scripts/kind-anubis.sh status   read-only: is the gate there, does the door challenge a browser
#
# WHY. The Docker and QEMU lanes put Anubis in front of the public door (ANUBIS=1 / the prod default).
# On kind the optional-services switch that installs it is not part of the SSO slice, so a kind lane
# exposed through `make kind-tunnel` had no gate at all (2026-12-10). This script is that gate for kind.
#
# SHAPE. ingress-nginx -> anubis:8923 -> hugmesh-look-door:8080 -> fe-gateway. Anubis sits BEFORE the look
# door, so the per-Host look and /hug-domains.json keep working behind it. The manifest is the generator's
# own specs/cluster/manifests/anubis (pinned image, policy that lets /login, /bff/login and the health
# paths through); only TARGET is changed, to the look door. Ingresses are the ones kind-local-domains.sh
# labelled hugmesh.net/local-domains; `down` puts exactly those back.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
NS="${KIND_ANUBIS_NS:-hugmesh-frontend}"
CLUSTER="${KIND_CLUSTER_NAME:-hugmesh-local}"
CTX="${KIND_ANUBIS_CONTEXT:-kind-${CLUSTER}}"
KUBECTL="${KUBECTL:-kubectl}"
DOOR_SVC="hugmesh-look-door"; DOOR_PORT=8080
GATE_SVC="anubis";            GATE_PORT=8923
IMAGE="ghcr.io/techarohq/anubis:v1.25.0"
LABEL="hugmesh.net/local-domains"
k() { "${KUBECTL}" --context "${CTX}" "$@"; }
die() { echo "kind-anubis: $*" >&2; exit 1; }

repoint() {  # repoint SVC PORT : every labelled Ingress sends all its paths to SVC:PORT
  local svc="$1" port="$2" names n
  names="$(k -n "${NS}" get ingress -l "${LABEL}" -o name)"
  [ -n "${names}" ] || die "no Ingress labelled ${LABEL} in ${NS}: run 'make kind-domains' first"
  for n in ${names}; do
    k -n "${NS}" get "${n}" -o json \
      | SVC="${svc}" PORT="${port}" python3 -c '
import json,os,sys
d=json.load(sys.stdin)
for r in d["spec"].get("rules",[]):
    for p in (r.get("http") or {}).get("paths",[]):
        p["backend"]={"service":{"name":os.environ["SVC"],"port":{"number":int(os.environ["PORT"])}}}
d["metadata"].pop("managedFields",None)
json.dump(d,sys.stdout)' \
      | k apply -f - >/dev/null
    echo "  ${n#ingress.networking.k8s.io/} -> ${svc}:${port}"
  done
}

cmd_up() {
  [ -d "${REPO}/specs/cluster/manifests/anubis" ] || die "specs/cluster/manifests/anubis is missing from this checkout"
  k -n "${NS}" get svc "${DOOR_SVC}" >/dev/null 2>&1 || die "${DOOR_SVC} is not running: run 'make kind-domains' first"
  if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
    echo "pulling ${IMAGE}"; docker pull "${IMAGE}" >/dev/null || die "cannot pull ${IMAGE}"
  fi
  command -v kind >/dev/null 2>&1 && kind load docker-image --name "${CLUSTER}" "${IMAGE}" >/dev/null 2>&1 \
    || echo "  (kind load skipped: the node will pull ${IMAGE} itself)"
  echo "applying Anubis (TARGET = ${DOOR_SVC})"
  k kustomize "${REPO}/specs/cluster/manifests/anubis" \
    | sed -e "s#http://hugmesh-fe-gateway\\.${NS}\\.svc\\.cluster\\.local:8080#http://${DOOR_SVC}.${NS}.svc.cluster.local:${DOOR_PORT}#" \
    | k apply -f - >/dev/null
  # Anubis signs its challenge cookies with a key; without one it makes a random key at every start and
  # every visitor's solved challenge dies with the pod. Keep one in a Secret, made once, never printed.
  if ! k -n "${NS}" get secret hugmesh-anubis-key >/dev/null 2>&1; then
    k -n "${NS}" create secret generic hugmesh-anubis-key \
      --from-literal=ED25519_PRIVATE_KEY_HEX="$(openssl rand -hex 32)" >/dev/null
  fi
  k -n "${NS}" set env deploy/hugmesh-anubis --from=secret/hugmesh-anubis-key >/dev/null
  k -n "${NS}" rollout status deploy/hugmesh-anubis --timeout=300s >/dev/null \
    || die "hugmesh-anubis never became ready: kubectl -n ${NS} describe deploy/hugmesh-anubis"
  echo "sending the domain Ingresses through the gate"
  repoint "${GATE_SVC}" "${GATE_PORT}"
  cmd_status
}

cmd_down() {
  echo "sending the domain Ingresses back to the look door"
  repoint "${DOOR_SVC}" "${DOOR_PORT}"
  k -n "${NS}" delete deploy/hugmesh-anubis svc/"${GATE_SVC}" secret/hugmesh-anubis-key --ignore-not-found >/dev/null 2>&1 || true
  k -n "${NS}" get configmap -o name | sed -n '/hugmesh-anubis-policy/p' | xargs -r k -n "${NS}" delete --ignore-not-found >/dev/null
  echo "Anubis removed"
}

cmd_status() {
  local host code body
  k -n "${NS}" get deploy hugmesh-anubis >/dev/null 2>&1 || { echo "Anubis: not installed"; return 1; }
  k -n "${NS}" get deploy hugmesh-anubis -o jsonpath='Anubis: {.status.readyReplicas}/{.spec.replicas} ready{"\n"}'
  k -n "${NS}" get ingress -l "${LABEL}" -o jsonpath='{range .items[*]}{.metadata.name}{" -> "}{.spec.rules[0].http.paths[0].backend.service.name}{"\n"}{end}'
  host="$(k -n "${NS}" get ingress -l "${LABEL}" -o jsonpath='{.items[0].spec.rules[0].host}')"
  [ -n "${host}" ] || return 0
  # a browser-looking request to a content path must be challenged, not served
  body="$(curl -sk --max-time 20 --resolve "${host}:8443:127.0.0.1" -A 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/120 Safari/537.36' "https://${host}:8443/" || true)"
  code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 --resolve "${host}:8443:127.0.0.1" -A 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/120 Safari/537.36' "https://${host}:8443/" || true)"
  if grep -qiE "not a bot|within\.website|anubis" <<<"${body}"; then
    echo "challenge: a browser request to https://${host}/ is answered by Anubis (HTTP ${code})"
  else
    echo "NO CHALLENGE: https://${host}/ answered HTTP ${code} without Anubis" >&2; return 2
  fi
}

case "${1:-}" in
  up) cmd_up ;;
  down) cmd_down ;;
  status) cmd_status ;;
  *) echo "usage: $0 up|down|status" >&2; exit 2 ;;
esac
