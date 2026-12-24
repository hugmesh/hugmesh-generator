#!/usr/bin/env bash
# test-optional-eso-live.sh — a service left out of a build has its ExternalSecrets
# (and Vault generators) removed from what ArgoCD applies, not only from the baked
# copy (issue #530, audit item 1).
#
# The defect this pins: gate_optional_services() removed
# manifests/external-secrets/<svc>-externalsecrets.yaml and its kustomization line
# from the BAKED tree. apps/04-external-secrets-config.yaml serves that directory
# from git, so every deselected service's ExternalSecrets were still applied.
# The fix inserts one `$patch: delete` entry per object into the baked Application.
#
# Static part (no tools): what the gate inserts, for whom, and that every target
# selects exactly one object of the git-served set. Render part (kubectl or
# kustomize): the git render through the baked Application equals the baked intent,
# and without the entries it does not. Exits 2 when it cannot render.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RENDER="${REPO}/tests/scripts/lib/idp_issuer_render.py"
GIT="${REPO}/specs/cluster/manifests/external-secrets"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
N=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; N=$((N + 1)); }
# shellcheck disable=SC2329  # called by the sourced gate
info() { :; }
# shellcheck disable=SC2329
warn() { printf 'WARN %s\n' "$*" >&2; }

ALL="akkoma tuwunel phpbb games owncast tube character-studio character-forge home headwind attestation-server egress-vpn tor workloadConsole edge-ai edge-ai-analysis edge-ai-tts assistant"

# gated <OPTIONAL_SERVICES> -> path of the baked cluster tree
gated() {
    local s
    s="$(mktemp -d "${WORK}/sys.XXXXXX")"
    mkdir -p "${s}/var/lib/hugmesh"
    cp -r "${REPO}/specs/cluster" "${s}/var/lib/hugmesh/cluster"
    ( # shellcheck source=scripts/_optional-services-lib.sh
      . "${REPO}/scripts/_optional-services-lib.sh"
      SYSROOT="${s}"; OPTIONAL_SERVICES="$1"; EXCLUDE_SERVICES=""; ENABLE_GAMES=0; ENV=test
      USER_LEVEL_SERVICES="akkoma tuwunel phpbb games owncast tube character-studio character-forge"
      gate_optional_services ) >"${WORK}/gate.log" 2>&1 || { cat "${WORK}/gate.log"; return 1; }
    printf '%s\n' "${s}/var/lib/hugmesh/cluster"
}

echo "== static =="
T_ALL="$(gated "${ALL}")" || exit 1
cmp -s "${T_ALL}/apps/04-external-secrets-config.yaml" "${REPO}/specs/cluster/apps/04-external-secrets-config.yaml" \
    && ok "everything selected: apps/04 is byte-identical" \
    || bad "everything selected: the gate changed apps/04"

T_NONE="$(gated "")" || exit 1
APP="${T_NONE}/apps/04-external-secrets-config.yaml"
if python3 - "${APP}" "${GIT}" <<'PY'
import os, sys, yaml
app, git = sys.argv[1], sys.argv[2]
patches = yaml.safe_load(open(app))["spec"]["source"]["kustomize"]["patches"]
deletes = [p for p in patches if "$patch: delete" in p.get("patch", "")]
kz = yaml.safe_load(open(os.path.join(git, "kustomization.yaml")))
objs = []
for f in kz["resources"]:
    for d in yaml.safe_load_all(open(os.path.join(git, f))):
        if d:
            objs.append((f, d["apiVersion"].split("/")[0], d["kind"], d["metadata"]["name"]))
want = {(g, k, n) for f, g, k, n in objs
        if f in ("akkoma-externalsecrets.yaml", "tuwunel-externalsecrets.yaml",
                 "headwind-externalsecrets.yaml", "attestation-server-externalsecrets.yaml")}
got = set()
rc = 0
for p in deletes:
    t = p["target"]
    key = (t["group"], t["kind"], t["name"])
    hits = [o for o in objs if (o[1], o[2], o[3]) == key]
    if len(hits) != 1:
        print("  FAIL target %s selects %d objects of the served set" % (key, len(hits))); rc = 1
    got.add(key)
if got != want:
    print("  FAIL deleted %s, expected %s" % (sorted(got ^ want), "the four deselected files' objects")); rc = 1
print("  (%d delete entries, %d objects)" % (len(deletes), len(want)))
sys.exit(rc)
PY
then ok "nothing selected: one delete per object of the four wired files, each target selects exactly one object"
else bad "nothing selected: the delete entries do not match the served objects"; fi
grep -q 'tube-externalsecrets' "${APP}" \
    && bad "tube's file is not served from git, yet it got delete entries (they would fail the render)" \
    || ok "tube's unwired file gets no entry"

T_TWICE="$(gated "")" || exit 1
( . "${REPO}/scripts/_optional-services-lib.sh"
  cp -r "${REPO}/specs/cluster/manifests/external-secrets/." "${T_TWICE}/manifests/external-secrets/"
  _opt_drop_served_eso "${T_TWICE}" akkoma-externalsecrets.yaml ) >/dev/null 2>&1
[ "$(grep -c 'NOT SELECTED: akkoma-externalsecrets.yaml' "${T_TWICE}/apps/04-external-secrets-config.yaml")" -eq 4 ] \
    && ok "a second call inserts nothing (idempotent)" || bad "a second call inserted again"

echo "== render =="
if ! command -v kustomize >/dev/null 2>&1 && ! command -v kubectl >/dev/null 2>&1; then
    echo "FATAL: needs kustomize or kubectl to render what ArgoCD renders" >&2
    printf '\n%d passed, %d failed (render part not run)\n' "${P}" "${N}"
    exit 2
fi
diffcount() {
    python3 "${RENDER}" oracle "$1" "${GIT}" "$2" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("ERR " + d["error"][:300] if d["error"] else len(d["diff"]))'
}
r="$(diffcount "${APP}" "${T_NONE}/manifests/external-secrets")"
[ "${r}" = 0 ] && ok "nothing selected: the git render through the baked Application matches the baked intent" \
    || bad "nothing selected: the git render differs from the baked intent (${r})"
for n in akkoma-proxy-mtls akkoma-admin tuwunel-admin headwind-db-auth attestation-server-smtp; do
    c="$(python3 "${RENDER}" count "${APP}" "${GIT}" "name: ${n}" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["error"] or d["counts"]["name: '"${n}"'"])')"
    [ "${c}" = 0 ] && ok "rendered without ${n}" || bad "${n} still rendered (${c})"
done
r="$(diffcount "${REPO}/specs/cluster/apps/04-external-secrets-config.yaml" "${GIT}")"
[ "${r}" = 0 ] && ok "the shipped Application renders git unchanged" || bad "the shipped Application changes the render (${r})"
# Control: the same deselection without the entries is the old, broken behaviour.
sed '/NOT SELECTED:/,/metadata: { name: /d' "${APP}" >"${WORK}/04-control.yaml"
r="$(diffcount "${WORK}/04-control.yaml" "${T_NONE}/manifests/external-secrets")"
[ "${r}" != 0 ] && ok "control: without the entries the deselected objects stay live (diff ${r})" \
    || bad "control: removing the entries changed nothing (the suite cannot see the bug)"

printf '\n%d passed, %d failed\n' "${P}" "${N}"
[ "${N}" -eq 0 ]
