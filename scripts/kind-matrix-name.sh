#!/usr/bin/env bash
# kind-matrix-name.sh — what the kind lane's Matrix homeserver is CALLED (the part after the colon in
# @magus:<name> and #general:<name>). Default hugmesh.net; for a look-domain lane you want your own.
#
#   scripts/kind-matrix-name.sh status
#   scripts/kind-matrix-name.sh sync --wipe                     rename to what the domain's settings say
#   scripts/kind-matrix-name.sh set chat.example.org --wipe   rename (re-identifies EVERYTHING)
#   scripts/kind-matrix-name.sh reset --wipe                    back to the built-in hugmesh.net
#
# A homeserver cannot be renamed in place: accounts, rooms and keys all embed the name. So `set`/`reset`
# REQUIRE --wipe and then delete the homeserver's data volume contents (test data on this lane: accounts
# are created again on first sign-in, rooms by the default-room option). The Vault admin token for the
# server's own user dies with it; re-mint it afterwards (the script says how).
set -uo pipefail
CTX="${KIND_CONTEXT:-kind-hugmesh-local}"; NS=hugmesh-backend
K() { kubectl --context "${CTX}" -n "${NS}" "$@"; }
fail() { echo "FAIL: $1" >&2; exit "${2:-1}"; }
cmd="${1:-status}"; name="${2:-}"; wipe="${3:-}"
if [ "${cmd}" = "sync" ]; then     # the name the domain's own settings ask for (tuwunel server_name; empty = the domain)
  HERE="$(cd "$(dirname "$0")" && pwd)"; LOOKS="${KIND_LOOKS_DIR:-${HERE}/../tests/stack/.looks}"
  eval "$(cd "${HERE}/../studio" && "${PYTHON:-python3}" -m hugmesh_studio.core.app_attributes kind-matrix "${LOOKS}/domains.json")" || fail "could not read the domain settings"
  [ -n "${KM_SERVER_NAME:-}" ] || fail "no real public domain recorded" 2
  now="$(K get configmap matrix-server-name -o jsonpath='{.data.name}' 2>/dev/null || true)"
  [ "${now:-hugmesh.net}" = "${KM_SERVER_NAME}" ] && { echo "already ${KM_SERVER_NAME}"; exit 0; }
  cmd=set; name="${KM_SERVER_NAME}"; wipe="${2:-}"
fi
case "${cmd}" in
  status) K get configmap matrix-server-name -o jsonpath='name={.data.name}{"\n"}' 2>/dev/null || echo "built-in: hugmesh.net"; exit 0 ;;
  set)
    printf '%s' "${name}" | grep -E '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' >/dev/null || fail "name '${name}' is not a lower-case DNS name" 2
    [ "${wipe}" = "--wipe" ] || fail "renaming wipes the homeserver data; add --wipe to confirm" 2
    K create configmap matrix-server-name --from-literal="name=${name}" --from-literal="well-known-server=${name}:443" \
      --dry-run=client -o yaml | K apply -f - >/dev/null || fail "ConfigMap"
    ;;
  reset)
    [ "${name}" = "--wipe" ] || fail "resetting wipes the homeserver data; add --wipe" 2
    K delete configmap matrix-server-name --ignore-not-found >/dev/null ;;
  *) fail "usage: $0 status | set <domain> --wipe | reset --wipe" 2 ;;
esac
echo "==> stopping tuwunel, clearing its data, starting it with the new name"
K scale deploy/tuwunel --replicas=0 >/dev/null; K wait --for=delete pod -l app.kubernetes.io/name=tuwunel --timeout=120s >/dev/null 2>&1
K delete job tuwunel-wipe --ignore-not-found >/dev/null
K apply -f - >/dev/null <<Y || fail "wipe job"
apiVersion: batch/v1
kind: Job
metadata: { name: tuwunel-wipe, namespace: ${NS}, labels: { app: tuwunel-wipe } }
spec:
  ttlSecondsAfterFinished: 120
  template:
    spec:
      restartPolicy: Never
      nodeSelector: { hugmesh.net/backend: "true" }
      containers:
        - name: wipe
          image: busybox:1.36
          command: ["sh","-c","find /data -mindepth 1 -delete && echo wiped"]
          volumeMounts: [{ name: data, mountPath: /data }]
      volumes: [{ name: data, persistentVolumeClaim: { claimName: tuwunel-data } }]
Y
K wait --for=condition=complete job/tuwunel-wipe --timeout=120s >/dev/null 2>&1; K logs job/tuwunel-wipe 2>/dev/null | tail -1
K scale deploy/tuwunel --replicas=1 >/dev/null; K rollout status deploy/tuwunel --timeout=240s | tail -1
echo "==> homeserver renamed. Next: re-mint the server-user token (Vault hugmesh/tuwunel-admin) and run scripts/kind-default-room.sh on <room>."
