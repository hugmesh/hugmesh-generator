#!/usr/bin/env bash
# home-assistant-open.sh — open Home Assistant's own pages on this computer (optional slug `home`).
#
#   scripts/home-assistant-open.sh [--context NAME] [--port 8123] [--show-login]
#
# The mesh does not publish Home Assistant: only the home BFF may reach it. An operator still
# needs its pages, to add devices, rooms, floors and the building labels. This forwards them to
# 127.0.0.1 on this computer, through the cluster's API, until you press Ctrl+C.
#
# home-assistant-connect.sh made the owner account and put its login in Vault, at
# secret/<brand>/home-assistant. --show-login prints it here; that needs VAULT_TOKEN with read
# access to that path (default: the vault-bootstrap Secret, where the cluster has one).
# Environment: BRAND (hugmesh), VAULT_KV_MOUNT (secret).
set -euo pipefail

BRAND="${BRAND:-hugmesh}"
VPATH="${VAULT_KV_MOUNT:-secret}/${BRAND}/home-assistant"
PORT=8123; SHOW=""
K=(kubectl)
while [ $# -gt 0 ]; do
  case "$1" in
    --context) K+=(--context "${2:?--context needs a name}"); shift 2 ;;
    --port) PORT="${2:?--port needs a number}"; shift 2 ;;
    --show-login) SHOW=1; shift ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
fail() { echo "ERROR: $*" >&2; exit 1; }

"${K[@]}" -n "${BRAND}-home" get service home-assistant >/dev/null \
  || fail "no Home Assistant here; is the home service switched on for this mesh?"

if [ -n "${SHOW}" ]; then
  if [ -z "${VAULT_TOKEN:-}" ]; then
    VAULT_TOKEN="$("${K[@]}" -n vault get secret vault-bootstrap -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true)"
  fi
  [ -n "${VAULT_TOKEN}" ] || fail "set VAULT_TOKEN to a token that may read ${VPATH}"
  for field in username password; do
    value="$(printf '%s\n' "${VAULT_TOKEN}" | "${K[@]}" -n vault exec -i vault-0 -c vault -- \
      env VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true \
      sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; exec vault kv get -field="$1" "$2"' sh "${field}" "${VPATH}")" \
      || fail "Vault has no ${field} at ${VPATH}; run scripts/home-assistant-connect.sh first"
    printf '%s: %s\n' "${field}" "${value}"
  done
else
  echo "The owner's login is in Vault at ${VPATH} (--show-login prints it)."
fi
echo "Open http://127.0.0.1:${PORT} in a browser. Ctrl+C closes it."
exec "${K[@]}" -n "${BRAND}-home" port-forward --address 127.0.0.1 service/home-assistant "${PORT}:8123" >/dev/null
