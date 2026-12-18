#!/usr/bin/env bash
# kind-default-room.sh — the cluster lane's switch for the default Matrix room (app attributes
# tuwunel.default_room / tuwunel.default_room_name; the same declaration the Studio GUI/TUI/CLI and
# the admin web editor edit).
#
#   bash scripts/kind-default-room.sh on [NAME]   one public room #NAME (default: general) that every
#                                                 member is joined into; NAME: lower-case letters,
#                                                 digits, . _ -
#   bash scripts/kind-default-room.sh off         stop auto-joining (the room itself is kept)
#   bash scripts/kind-default-room.sh sync                        follow the domain's own settings (tuwunel default_room*, server_name)
#   bash scripts/kind-default-room.sh status      what is set, and what the last room job said
#
# Writes the ConfigMap matrix-default-room (ns hugmesh-backend) that tuwunel (new members) and the
# tuwunel-default-room Job (creating the room, existing members) read, restarts tuwunel to pick it
# up, and runs the job. Needs the privileged Matrix token (Secret tuwunel-admin) for the job to act;
# without it the job says so and the auto-join for NEW members still takes effect once the room exists.
set -uo pipefail
CTX="${KIND_CONTEXT:-kind-hugmesh-local}"; NS=hugmesh-backend; SERVER="${MATRIX_SERVER_NAME:-hugmesh.net}"
K() { kubectl --context "${CTX}" -n "${NS}" "$@"; }
fail() { echo "FAIL: $1" >&2; exit "${2:-1}"; }
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="${HERE}/.."; PY="${PYTHON:-python3}"
LOOKS="${KIND_LOOKS_DIR:-${ROOT}/tests/stack/.looks}"
cmd="${1:-status}"
if [ "${cmd}" = "sync" ]; then   # follow the domain's own settings (Studio GUI/TUI/CLI, admin console)
  [ -f "${LOOKS}/domains.json" ] || fail "no domains.json under ${LOOKS} (set KIND_LOOKS_DIR)" 2
  eval "$(cd "${ROOT}/studio" && "${PY}" -m hugmesh_studio.core.app_attributes kind-matrix "${LOOKS}/domains.json")" || fail "could not read the domain settings"
  [ -n "${KM_DOMAIN:-}" ] || fail "no real public domain recorded" 2
  SERVER="${KM_SERVER_NAME}"; TOPIC="${KM_DEFAULT_ROOM_TOPIC:-}"
  if [ -n "${KM_DEFAULT_ROOM}" ]; then set -- on "${KM_DEFAULT_ROOM_NAME}"; else set -- off; fi
  cmd="$1"
fi
case "${cmd}" in
  on)
    name="${2:-general}"
    printf '%s' "${name}" | grep -E '^[a-z0-9][a-z0-9._-]{0,39}$' >/dev/null \
      || fail "room name '${name}' must be lower-case letters, digits, . _ - (max 40)" 2
    K create configmap matrix-default-room --from-literal="name=${name}" \
      --from-literal="auto-join=[\"#${name}:${SERVER}\"]" --from-literal="topic=${TOPIC:-}" --dry-run=client -o yaml | K apply -f - >/dev/null \
      || fail "could not write ConfigMap matrix-default-room"
    echo "==> default room ON: #${name}:${SERVER}"
    ;;
  off)
    K create configmap matrix-default-room --from-literal="name=" --from-literal="auto-join=[]" \
      --dry-run=client -o yaml | K apply -f - >/dev/null || fail "could not write ConfigMap matrix-default-room"
    echo "==> default room OFF (auto-join cleared; the room is kept)"
    ;;
  status)
    K get configmap matrix-default-room -o jsonpath='name={.data.name} auto-join={.data.auto-join}{"\n"}' 2>/dev/null \
      || echo "default room: never configured (off)"
    K logs job/tuwunel-default-room --tail=6 2>/dev/null || true
    exit 0 ;;
  *) fail "usage: $0 on [NAME] | off | status" 2 ;;
esac
K rollout restart deploy/tuwunel >/dev/null && K rollout status deploy/tuwunel --timeout=240s | tail -1
# Run the room job now (it is a PostSync hook, so Argo only runs it on a sync): the same Job spec,
# minus the hook annotations, under a one-off name.
K delete job tuwunel-default-room-now --ignore-not-found >/dev/null
python3 - "$(dirname "$0")/../specs/cluster/manifests/tuwunel/default-room-job.yaml" <<'PY' | K apply -f - >/dev/null || fail "could not start the room job"
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "Job":
        d["metadata"]["name"] = "tuwunel-default-room-now"
        d["metadata"].pop("annotations", None)
        print(yaml.safe_dump(d))
PY
K wait --for=condition=complete job/tuwunel-default-room-now --timeout=180s >/dev/null 2>&1
K logs job/tuwunel-default-room-now --tail=8 2>/dev/null
