#!/usr/bin/env bash
# kind-headscale.sh — a tailnet control server on the kind lane, so a machine elsewhere (a Windows PC)
# can join the mesh and share its CPU/GPU with the backend and AI pools.
#
#   HS_HOST=hs.example.org scripts/kind-headscale.sh up      build+load the image, deploy, publish HS_HOST
#   HS_HOST=hs.example.org scripts/kind-headscale.sh token [ROLE] [NODE_NAME]
#                                                            mint a single-use join token into a 0600 FILE
#                                                            (printed: its path only, never the value)
#   scripts/kind-headscale.sh status
#
# HS_HOST must sit under the lane's access domain (tokens refuse any other) and be added to the
# Cloudflare tunnel by the operator: Public hostname HS_HOST -> https://127.0.0.1:8443, No TLS Verify.
# Tailscale clients speak their own protocol to this host, so it is NOT behind the Anubis challenge
# (that is for browsers); the control server authenticates every node itself (pre-auth keys / SSH-signed tokens).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="${HERE}/.."
CTX="${KIND_CONTEXT:-kind-hugmesh-local}"; NS=hugmesh-pki
HS_HOST="${HS_HOST:-}"; MESH="${HEADSCALE_MESH_ID:-hugmesh-local}"
K() { kubectl --context "${CTX}" -n "${NS}" "$@"; }
fail() { echo "FAIL: $1" >&2; exit "${2:-1}"; }
domain_of() { printf '%s' "$1" | awk -F. '{n=NF; print $(n-1)"."$n}'; }
cmd="${1:-status}"
case "${cmd}" in
  up)
    [ -n "${HS_HOST}" ] || fail "set HS_HOST (for example hs.<your-domain>)" 2
    printf '%s' "${HS_HOST}" | grep -E '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' >/dev/null || fail "HS_HOST '${HS_HOST}' is not a lower-case DNS name" 2
    DOM="$(domain_of "${HS_HOST}")"
    docker image inspect hugmesh-headscale:local >/dev/null 2>&1 || {
      docker build --network host -t hugmesh-headscale:local "${ROOT}/tests/stack/headscale" >/dev/null || fail "image build"; }
    kind load docker-image hugmesh-headscale:local --name "${CTX#kind-}" >/dev/null || fail "kind load"
    K create configmap headscale-policy --from-file=policy.hujson.tmpl="${ROOT}/specs/etc/headscale/policy.hujson.tmpl" \
      --dry-run=client -o yaml | K apply -f - >/dev/null || fail "policy ConfigMap"
    sed -e "s#value: \"hugmesh.net\" }#value: \"${DOM}\" }#" \
        -e "s#name: HEADSCALE_SERVER_URL, value: \"\"#name: HEADSCALE_SERVER_URL, value: \"https://${HS_HOST}\"#" \
        "${HERE}/kind-headscale/headscale.yaml" | K apply -f - >/dev/null || fail "apply"
    cat <<Y | K apply -f - >/dev/null || fail "ingress"
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: { name: headscale-door, namespace: ${NS}, annotations: { nginx.ingress.kubernetes.io/proxy-read-timeout: "3600", nginx.ingress.kubernetes.io/proxy-send-timeout: "3600" } }
spec:
  ingressClassName: nginx-internal
  rules:
    - host: ${HS_HOST}
      http: { paths: [{ path: /, pathType: Prefix, backend: { service: { name: headscale-kind, port: { number: 8080 } } } }] }
Y
    K rollout status deploy/headscale --timeout=240s | tail -1
    echo "==> headscale up for https://${HS_HOST}. Add that hostname to the Cloudflare tunnel (-> https://127.0.0.1:8443, No TLS Verify)."
    ;;
  token)
    role="${2:-user}"; node="${3:-}"
    [ -n "${HS_HOST}" ] || fail "set HS_HOST" 2
    OUT="${HOME}/.local/share/hugmesh-local-only/headscale-join-$(date +%Y%m%d%H%M%S).token"
    KEY="$(K exec deploy/headscale -- headscale preauthkeys create --user hugmesh --tags tag:hugmesh --expiration 24h 2>/dev/null | tail -1)"
    [ -n "${KEY}" ] || fail "headscale could not mint a pre-auth key"
    ( umask 077
      HS_KEY="${KEY}" HS_HOST="${HS_HOST}" HS_ROLE="${role}" HS_NODE="${node}" HS_MESH="${MESH}" PYTHONPATH="${ROOT}/studio" \
      python3 - >"${OUT}" <<'PY'
import os
from hugmesh_studio.core import mesh_token as m
mesh = os.environ["HS_MESH"]; host = os.environ["HS_HOST"]
m.ensure_issuer(mesh)
dom = ".".join(host.split(".")[-2:])
print(m.issue(key_path=m.issuer_key_path(mesh), mesh=mesh, domain=dom, role=os.environ["HS_ROLE"], shell=False,
              login_server="https://" + host, auth_key=os.environ["HS_KEY"], lifetime_s=86400,
              node_name=os.environ["HS_NODE"], interactive=False))
PY
    ) || { rm -f "${OUT}"; fail "could not sign the token"; }
    unset KEY
    [ -s "${OUT}" ] || fail "empty token file"
    echo "==> token written (mode 0600, single use, 24 h): ${OUT}"
    ;;
  status) K get deploy,pod,svc,ingress -l app.kubernetes.io/name=headscale 2>&1 | head; K get ingress headscale-door 2>&1 | tail -1 ;;
  *) fail "usage: $0 up | token [ROLE] [NODE] | status" 2 ;;
esac
