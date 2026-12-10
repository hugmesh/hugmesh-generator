#!/usr/bin/env bash
# seed-argocd-effector-token.sh — give the admin-BFF a credential for ArgoCD.
#
# WHY THIS EXISTS. The admin console's /admin/argocd page, and the app-store
# effector, call ArgoCD through the admin-bff with a bearer token read from the
# Secret `appstore-effector-tokens` (key argocd-auth-token), which ESO fills from
# Vault `secret/<brand>/appstore-effector-tokens` property `argocd_auth_token`.
# Nothing in the tree ever created that value (the ExternalSecret's own header calls
# it "operator-seeded"), so on every cluster the ExternalSecret sat in
# SecretSyncedError, the BFF's env var stayed empty, and the page showed nothing.
# gen-cluster-secrets.sh cannot mint it: the token is created BY ArgoCD.
#
# WHAT IT DOES (idempotent):
#   1. Declares an `admin-bff` ArgoCD account with the apiKey capability and a
#      least-privilege role (read + sync applications) in argocd-cm / argocd-rbac-cm.
#   2. If Vault already holds a token that ArgoCD still accepts, stops there.
#   3. Otherwise signs in as the built-in admin (initial-admin Secret, or
#      ARGOCD_ADMIN_PASSWORD), mints an API token for `admin-bff`, and writes it to
#      Vault WITHOUT it ever appearing on a command line or in output.
#   4. Nudges ESO to sync and restarts the admin-bff so it reads the new Secret.
#
# The token is passed only through stdin / a 0600 temp file and is never echoed.
# A missing admin credential is a hard failure with the reason, not a silent skip.
#
# ENV: ROOT_TOKEN (Vault root token; read from Secret vault/vault-bootstrap when
#      unset), BRAND (Vault path segment, default hugmesh), ARGOCD_NS (devops),
#      BFF_NS (hugmesh-backend), ARGOCD_ADMIN_PASSWORD (optional override),
#      FORCE=1 (mint a new token even if the stored one still works).
set -euo pipefail
set +x

BRAND="${BRAND:-hugmesh}"
ARGOCD_NS="${ARGOCD_NS:-devops}"
BFF_NS="${BFF_NS:-hugmesh-backend}"
ACCOUNT="${ACCOUNT:-admin-bff}"
VAULT_PATH="secret/${BRAND}/appstore-effector-tokens"
PF_PORT="${PF_PORT:-18443}"

log() { echo "==> $*"; }
die() { echo "seed-argocd-effector-token: $*" >&2; exit 1; }

command -v kubectl >/dev/null || die "kubectl is required"
command -v jq >/dev/null || die "jq is required"
command -v curl >/dev/null || die "curl is required"

TMP="$(mktemp -d)"
PF_PID=""
cleanup() {
  [ -z "${PF_PID}" ] || kill "${PF_PID}" 2>/dev/null || true
  rm -rf "${TMP}"
}
trap cleanup EXIT
chmod 700 "${TMP}"

if [ -z "${ROOT_TOKEN:-}" ]; then
  ROOT_TOKEN="$(kubectl -n vault get secret vault-bootstrap -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true)"
fi
[ -n "${ROOT_TOKEN}" ] || die "no Vault root token (ROOT_TOKEN unset and Secret vault/vault-bootstrap missing)"

vault_exec() {
  kubectl -n vault exec -i vault-0 -c vault -- env \
    VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true VAULT_TOKEN="${ROOT_TOKEN}" \
    vault "$@"
}

# ── 1) the account + its role ──────────────────────────────────────────────────
log "Declaring ArgoCD account '${ACCOUNT}' (apiKey) with a read+sync role"
kubectl -n "${ARGOCD_NS}" patch configmap argocd-cm --type merge \
  -p "{\"data\":{\"accounts.${ACCOUNT}\":\"apiKey\"}}" >/dev/null

POLICY_LINES=(
  "p, role:${ACCOUNT}, applications, get, */*, allow"
  "p, role:${ACCOUNT}, applications, sync, */*, allow"
  "g, ${ACCOUNT}, role:${ACCOUNT}"
)
CURRENT_POLICY="$(kubectl -n "${ARGOCD_NS}" get configmap argocd-rbac-cm -o jsonpath='{.data.policy\.csv}' 2>/dev/null || true)"
NEW_POLICY="${CURRENT_POLICY}"
for line in "${POLICY_LINES[@]}"; do
  case $'\n'"${NEW_POLICY}"$'\n' in
    *$'\n'"${line}"$'\n'*) ;;
    *) NEW_POLICY="${NEW_POLICY:+${NEW_POLICY}$'\n'}${line}" ;;
  esac
done
if [ "${NEW_POLICY}" != "${CURRENT_POLICY}" ]; then
  jq -n --arg p "${NEW_POLICY}" '{data: {"policy.csv": $p}}' > "${TMP}/rbac-patch.json"
  kubectl -n "${ARGOCD_NS}" patch configmap argocd-rbac-cm --type merge --patch-file "${TMP}/rbac-patch.json" >/dev/null
fi

# ── port-forward to argocd-server ───────────────────────────────────────────────
kubectl -n "${ARGOCD_NS}" port-forward svc/argocd-server "${PF_PORT}:443" >/dev/null 2>&1 &
PF_PID=$!
for _ in $(seq 1 30); do
  curl -sk -m 3 -o /dev/null "https://127.0.0.1:${PF_PORT}/api/version" && break
  sleep 2
done
curl -sk -m 5 -o /dev/null "https://127.0.0.1:${PF_PORT}/api/version" \
  || die "argocd-server is not answering through the port-forward (is it Ready in ${ARGOCD_NS}?)"

# token_works <file with the token>: 0 iff ArgoCD accepts it for an applications read
token_works() {
  local code
  code="$(curl -sk -m 10 -o /dev/null -w '%{http_code}' \
    -H "@${TMP}/auth-header" "https://127.0.0.1:${PF_PORT}/api/v1/applications" 2>/dev/null || true)"
  [ "${code}" = "200" ]
}
write_auth_header() { # <token file>
  { printf 'Authorization: Bearer '; tr -d '\n' < "$1"; printf '\n'; } > "${TMP}/auth-header"
  chmod 600 "${TMP}/auth-header"
}

# ── 2) is the stored token still good? ─────────────────────────────────────────
if [ "${FORCE:-0}" != "1" ] && vault_exec kv get -field=argocd_auth_token "${VAULT_PATH}" > "${TMP}/stored" 2>/dev/null \
   && [ -s "${TMP}/stored" ]; then
  chmod 600 "${TMP}/stored"
  write_auth_header "${TMP}/stored"
  if token_works; then
    log "Vault already holds an ArgoCD token that ArgoCD accepts — not minting a new one"
    SKIP_MINT=1
  fi
  [ -n "${SKIP_MINT:-}" ] || log "The stored ArgoCD token is no longer accepted (ArgoCD reinstalled or the account recreated) — minting a new one"
fi

# Minting is skipped (not the whole script) when the stored token is still good:
# the placeholder, the ESO nudge and the BFF restart below must still run, because a
# token that is in Vault but not yet in the BFF's Secret is exactly the half-done
# state a previous interrupted run leaves behind.
if [ -z "${SKIP_MINT:-}" ]; then

# ── 3) mint ─────────────────────────────────────────────────────────────────────
ADMIN_PW="${ARGOCD_ADMIN_PASSWORD:-}"
if [ -z "${ADMIN_PW}" ]; then
  ADMIN_PW="$(kubectl -n "${ARGOCD_NS}" get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"
fi
[ -n "${ADMIN_PW}" ] || die "no ArgoCD admin credential: Secret ${ARGOCD_NS}/argocd-initial-admin-secret is gone and ARGOCD_ADMIN_PASSWORD is unset. Set it, or seed ${VAULT_PATH} property argocd_auth_token by hand."

jq -n --arg u admin --arg p "${ADMIN_PW}" '{username:$u,password:$p}' \
  | curl -sk -m 15 -X POST "https://127.0.0.1:${PF_PORT}/api/v1/session" \
      -H 'Content-Type: application/json' -d @- > "${TMP}/session.json" || true
unset ADMIN_PW
jq -r '.token // empty' "${TMP}/session.json" > "${TMP}/admin-token"
[ -s "${TMP}/admin-token" ] || die "ArgoCD admin sign-in failed (wrong password, or the admin account is disabled)"
chmod 600 "${TMP}/admin-token"
write_auth_header "${TMP}/admin-token"

# argocd-server reloads argocd-cm on a watch; the new account can take a few seconds to exist.
minted=""
for _ in $(seq 1 20); do
  curl -sk -m 15 -X POST "https://127.0.0.1:${PF_PORT}/api/v1/account/${ACCOUNT}/token" \
    -H "@${TMP}/auth-header" -H 'Content-Type: application/json' -d '{"name":"admin-bff-effector"}' \
    > "${TMP}/mint.json" || true
  jq -r '.token // empty' "${TMP}/mint.json" > "${TMP}/new-token"
  if [ -s "${TMP}/new-token" ]; then minted=1; break; fi
  sleep 3
done
rm -f "${TMP}/admin-token" "${TMP}/session.json" "${TMP}/auth-header"
[ -n "${minted}" ] || die "ArgoCD would not mint a token for '${ACCOUNT}' (account not recognised yet?)"
chmod 600 "${TMP}/new-token"

# prove it before storing it
write_auth_header "${TMP}/new-token"
token_works || die "the freshly minted token is not accepted for an applications read (RBAC policy not loaded?)"

# ── 4) store it — through stdin, never argv ─────────────────────────────────────
if vault_exec kv patch "${VAULT_PATH}" argocd_auth_token=- < "${TMP}/new-token" >/dev/null 2>&1; then
  :
else
  # no secret at that path yet: create it (the federation key stays operator-seeded)
  vault_exec kv put "${VAULT_PATH}" argocd_auth_token=- < "${TMP}/new-token" >/dev/null \
    || die "could not write ${VAULT_PATH} to Vault"
fi
log "Stored the ArgoCD token for '${ACCOUNT}' in Vault (${VAULT_PATH}, property argocd_auth_token)"
fi

# The ExternalSecret maps BOTH properties and ESO refuses to build the Secret when
# either is absent, so a missing federation_auth_token would keep the ArgoCD one from
# ever landing. That property is a Casdoor superadmin JWT an operator seeds (it
# expires, so the script cannot mint a durable one). An EMPTY value reproduces what
# the admin-bff already does without it (empty Bearer) and is NEVER written over a
# value that is already there.
if ! vault_exec kv get -field=federation_auth_token "${VAULT_PATH}" >/dev/null 2>&1; then
  vault_exec kv patch "${VAULT_PATH}" federation_auth_token= >/dev/null \
    || die "could not write the federation_auth_token placeholder to ${VAULT_PATH}"
  log "federation_auth_token was absent: wrote an empty placeholder (seed a real superadmin JWT there to enable that leg)"
fi

# ── 5) ESO + the BFF ────────────────────────────────────────────────────────────
kubectl -n "${BFF_NS}" annotate externalsecret appstore-effector-tokens \
  "force-sync=$(date +%s)" --overwrite >/dev/null 2>&1 || true
for _ in $(seq 1 30); do
  kubectl -n "${BFF_NS}" get secret appstore-effector-tokens >/dev/null 2>&1 && break
  sleep 2
done
kubectl -n "${BFF_NS}" get secret appstore-effector-tokens >/dev/null 2>&1 \
  || die "ESO did not create Secret ${BFF_NS}/appstore-effector-tokens after the write"

BFF="$(kubectl -n "${BFF_NS}" get deploy -o name | grep -E 'admin-bff-api$' | head -1 || true)"
if [ -n "${BFF}" ]; then
  kubectl -n "${BFF_NS}" rollout restart "${BFF}" >/dev/null
  log "Restarted ${BFF#*/} so it reads the new Secret"
else
  log "No admin-bff deployment found in ${BFF_NS} — restart it yourself once it exists"
fi
log "Done. The admin console's ArgoCD page now has a credential."
