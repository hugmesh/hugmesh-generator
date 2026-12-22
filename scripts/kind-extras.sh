#!/usr/bin/env bash
# kind-extras.sh — what a kind lane needs beyond the lean core so every admin menu works:
#   forum + moderation (bff, db, ui), a headscale pod with its Vault keys seeded, and the lane's own
#   domain registered in the domain registry.
#
#   scripts/kind-extras.sh forum-mod             deploy the forum and moderation apps (loads their local images)
#   HS_HOST=hs.<domain> scripts/kind-extras.sh headscale   headscale pod + seed hugmesh/headscale-admin and
#                                                          hugmesh/mesh-token-issuer in the kind Vault (nothing printed)
#   scripts/kind-extras.sh seed-headscale-keys   only the Vault seeding (needs a running headscale pod)
#   scripts/kind-extras.sh lean                  HPA minReplicas 1 on the new apps
#   scripts/kind-extras.sh all                   forum-mod, headscale (when HS_HOST is set), lean
# Registering the domain needs a superadmin session, so it stays a Studio/admin action:
#   POST /bff/admin/domains  {clusterDomain, brand, org, nsPrefix, casdoorOrg, idp, brandTitle, headscaleUrl}
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="${HERE}/.."
CTX="${KIND_CONTEXT:-kind-hugmesh-local}"; CL="${CTX#kind-}"
GIT="git://gitops-repo-server.devops.svc.cluster.local/hugmesh-generator"
fail() { echo "FAIL: $1" >&2; exit 1; }
forum_mod() {
  for i in forum-bff-api forum-ui mod-bff-api mod-ui; do
    img="registry.hugmesh.net/hugmesh/hugmesh-${i}:main"
    docker image inspect "${img}" >/dev/null 2>&1 && kind load docker-image --name "${CL}" "${img}" >/dev/null 2>&1 \
      || echo "WARN: ${img} not loaded (the pod pulls it, or waits)"
  done
  for f in 32-mod-bff-db 33-mod-bff-api 38-forum-bff-db 39-forum-bff-api 46-mod-ui 49-forum-ui; do
    sed -e "s#repoURL: https://github.com/hugmesh/hugmesh-generator.git#repoURL: ${GIT}#" -e "s#targetRevision: main#targetRevision: HEAD#" \
      "${ROOT}/specs/cluster/apps/${f}.yaml" | kubectl --context "${CTX}" apply -f - >/dev/null || fail "apply ${f}"
  done
  echo "==> forum + moderation applied"
}
seed_keys() {
  command -v jq >/dev/null || true
  umask 077; D="$(mktemp -d "${TMPDIR:-/tmp}/kindextras.XXXXXX")"; trap 'rm -rf "$D"' RETURN
  MESH="${HEADSCALE_MESH_ID:-hugmesh-local}"
  TOK="$(kubectl --context "${CTX}" -n vault get secret vault-bootstrap -o jsonpath='{.data.token}' | base64 -d)"
  kubectl --context "${CTX}" -n hugmesh-pki exec deploy/headscale -- headscale apikeys create --expiration 8760h 2>/dev/null | tail -1 > "$D/api"
  [ -s "$D/api" ] || fail "headscale minted no API key"
  PYTHONPATH="${ROOT}/studio" python3 - "$MESH" "$D/priv" <<'PY' || fail "issuer key"
import sys, shutil
from hugmesh_studio.core import mesh_token as m
m.ensure_issuer(sys.argv[1]); shutil.copyfile(m.issuer_key_path(sys.argv[1]), sys.argv[2])
PY
  python3 - "$D" <<'PY'
import json, sys
d = sys.argv[1]
json.dump({"api-key": open(d + "/api").read().strip()}, open(d + "/api.json", "w"))
json.dump({"private-key": open(d + "/priv").read()}, open(d + "/priv.json", "w"))
PY
  for pair in "hugmesh/headscale-admin:$D/api.json" "hugmesh/mesh-token-issuer:$D/priv.json"; do
    kubectl --context "${CTX}" -n vault exec -i vault-0 -c vault -- env VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true VAULT_TOKEN="$TOK" \
      vault kv put "secret/${pair%%:*}" - < "${pair#*:}" >/dev/null || fail "vault write ${pair%%:*}"
    echo "==> seeded secret/${pair%%:*}"
  done
}
# post: what `make kind-up` runs after the bootstrap, for whatever KIND_ADDONS selected (all = every tier).
post() {
  local sel=",${KIND_ADDONS:-},"
  # local images the add-ons' pods run: load any first-party image the node lacks (idempotent)
  for img in $(docker images --format '{{.Repository}}:{{.Tag}}' | grep '^registry.hugmesh.net/hugmesh/.*:main$'); do
    kind load docker-image --name "${CL}" "${img}" >/dev/null 2>&1 || true
  done
  case "${sel}" in *,headscale,*|*,all,*)
    if [ -n "${HS_HOST:-}" ]; then bash "${HERE}/kind-headscale.sh" up && seed_keys
    else echo "==> headscale add-on selected; set HS_HOST=hs.<domain> to run the pod and seed its Vault keys"; fi ;; esac
  sleep 15; python3 "${ROOT}/specs/cluster/bootstrap/kind-local/kind-lean.py" "${CTX}" || true
  if [ -n "${KIND_REGISTER_DOMAIN:-}" ] && [ -n "${KIND_SUPERADMIN:-}" ] && [ -n "${KIND_SUPERADMIN_PASSFILE:-}" ]; then
    register_domain "${KIND_REGISTER_DOMAIN}" "${KIND_SUPERADMIN}" "${KIND_SUPERADMIN_PASSFILE}" || echo "WARN: domain not registered"
  fi
}
# register-domain DOMAIN USER PASSFILE — a superadmin session through the local door (127.0.0.1:8443), then POST /bff/admin/domains.
register_domain() {
  local dom="$1" user="$2" pf="$3" slug org
  [ -r "${pf}" ] || fail "password file ${pf} not readable"
  slug="${dom%%.*}"; umask 077; local T; T="$(mktemp -d "${TMPDIR:-/tmp}/kindreg.XXXXXX")"; trap 'rm -rf "$T"' RETURN
  python3 - "${pf}" "${user}" "$T/login.json" <<'PY'
import json, sys
json.dump({"username": sys.argv[2], "password": open(sys.argv[1]).read().strip()}, open(sys.argv[3], "w"))
PY
  local R=(--resolve "${dom}:8443:127.0.0.1" -k -s)
  [ "$(curl "${R[@]}" -c "$T/jar" -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d @"$T/login.json" "https://${dom}:8443/bff/login")" = 200 ] || fail "superadmin login"
  # No `grep -q` here: under pipefail it exits at the first match, curl takes SIGPIPE and the
  # pipeline reports FAILURE on a domain that WAS found (re-registering it). Read it all.
  if curl "${R[@]}" -b "$T/jar" "https://${dom}:8443/bff/admin/domains" | grep "\"${dom}\"" >/dev/null; then echo "==> ${dom} already registered"; return 0; fi
  python3 - "${dom}" "${slug}" "$T/dom.json" <<'PY'
import json, sys
d, s = sys.argv[1], sys.argv[2]
json.dump({"clusterDomain": d, "brand": s, "org": s, "caRef": "generate", "nsPrefix": s, "casdoorOrg": "hugmesh",
           "meshTag": "tag:" + s, "enabled": True, "idp": "superdomain", "brandTitle": s.capitalize(),
           "headscaleUrl": "https://hs." + d}, open(sys.argv[3], "w"))
PY
  [ "$(curl "${R[@]}" -b "$T/jar" -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d @"$T/dom.json" "https://${dom}:8443/bff/admin/domains")" = 201 ] \
    && echo "==> registered ${dom}" || fail "domain registration refused"
}
case "${1:-all}" in
  post) post ;;
  register-domain) register_domain "${2:?domain}" "${3:?user}" "${4:?password file}" ;;
  forum-mod) forum_mod ;;
  headscale) [ -n "${HS_HOST:-}" ] || fail "set HS_HOST (hs.<your-domain>)"; bash "${HERE}/kind-headscale.sh" up && seed_keys ;;
  seed-headscale-keys) seed_keys ;;
  lean) python3 "${ROOT}/specs/cluster/bootstrap/kind-local/kind-lean.py" "${CTX}" ;;
  all) forum_mod; [ -z "${HS_HOST:-}" ] || { bash "${HERE}/kind-headscale.sh" up && seed_keys; }; sleep 20; python3 "${ROOT}/specs/cluster/bootstrap/kind-local/kind-lean.py" "${CTX}" ;;
  *) fail "usage: $0 forum-mod | headscale | seed-headscale-keys | lean | all" ;;
esac
