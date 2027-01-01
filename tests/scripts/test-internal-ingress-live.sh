#!/usr/bin/env bash
# test-internal-ingress-live.sh — a RELEASE_STATE=internal mesh moves the games
# Ingresses and the web-tier NetworkPolicies to the internal controller on the
# LIVE cluster, not only in the baked copy (issue #530, audit item 3).
#
# The defect this pins: gate_env_apps() in the stage4 builders sed-edited the
# baked manifests/games-portal/ingress.yaml, manifests/casdoor-games/ingress.yaml
# and manifests/networkpolicy/tier-ingress.yaml. ArgoCD reads only the baked
# apps/*.yaml and serves every manifests/** directory from git, so those edits
# never reached the cluster: the two games Ingresses kept the public class (which
# no controller answers on an internal mesh) and the backend/frontend/games
# policies kept admitting only the public ingress-nginx namespace, cutting the
# internal facade off from be-gateway and fe-gateway.
#
# The fix moves the live change into one-line ops in the baked Applications
# (06-casdoor-games, 50-games, 08-networkpolicy) that gate_env_apps rewrites.
# This suite runs the REAL gate_env_apps from both builders over a scratch copy
# of specs/cluster, then renders each baked Application the way ArgoCD does
# (its kustomize.patches over the GIT directory) and checks:
#   A. internal: the git render equals what the builder meant (the baked copy),
#      every games Ingress is nginx-internal, and no policy admits the public
#      namespace;
#   B. public: the ops change nothing in the render;
#   C. control: without the ops the internal render diverges (the suite sees it);
#   D. a reordered from-list fails the render instead of overwriting another
#      namespace's entry (the `test` ops).
# Exits 2 (not a pass) without kustomize or kubectl.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RENDER="${REPO}/tests/scripts/lib/idp_issuer_render.py"
if ! command -v kustomize >/dev/null 2>&1 && ! command -v kubectl >/dev/null 2>&1; then
    echo "FATAL: needs kustomize or kubectl to render what ArgoCD renders" >&2
    exit 2
fi
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
N=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; N=$((N + 1)); }
# shellcheck disable=SC2329  # called by the extracted builder function
info() { :; }
# shellcheck disable=SC2329
warn() { :; }

extract_fn() { sed -n "/^$2() {/,/^}/p" "$1"; }

# gated_tree <builder> <RELEASE_STATE> -> path of the baked cluster tree
gated_tree() {
    local s
    s="$(mktemp -d "${WORK}/sys.XXXXXX")"
    mkdir -p "${s}/var/lib/hugmesh"
    cp -r "${REPO}/specs/cluster" "${s}/var/lib/hugmesh/cluster"
    ( SYSROOT="${s}"; ENV=test; RELEASE_STATE="$2"; CLUSTER_DOMAIN=hugmesh.net
      eval "$(extract_fn "${REPO}/$1" gate_env_apps)"
      gate_env_apps ) >"${WORK}/gate.log" 2>&1 || { cat "${WORK}/gate.log"; return 1; }
    printf '%s\n' "${s}/var/lib/hugmesh/cluster"
}

GIT="${REPO}/specs/cluster/manifests"
APPS="06-casdoor-games:casdoor-games 50-games:games 57-assistant:assistant 08-networkpolicy:networkpolicy"

oracle_diff() { # <app> <git-dir> <baked-dir> -> prints diff count, or ERR
    python3 "${RENDER}" oracle "$1" "$2" "$3" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("ERR " + d["error"][:300] if d["error"] else len(d["diff"]))'
}

matches() { # <app> <git-dir> <regex> -> one match per line, or ERR
    python3 "${RENDER}" match "$1" "$2" "$3" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("ERR " + d["error"][:300] if d["error"] else "\n".join(d["matches"]))'
}

for b in build-x86-host-stage4.sh build-rpi5-stage4.sh; do
    echo "== ${b}: RELEASE_STATE=internal =="
    T="$(gated_tree "${b}" internal)" || { bad "${b}: gate_env_apps failed"; continue; }
    for pair in ${APPS}; do
        app="${pair%%:*}"; dir="${pair#*:}"
        r="$(oracle_diff "${T}/apps/${app}.yaml" "${GIT}/${dir}" "${T}/manifests/${dir}")"
        [ "${r}" = 0 ] && ok "A ${app}: the git render is what the builder meant" \
            || bad "A ${app}: the git render differs from the baked intent (${r})"
    done
    for app in 50-games 06-casdoor-games; do
        dir=games; [ "${app}" = 06-casdoor-games ] && dir=casdoor-games
        cls="$(matches "${T}/apps/${app}.yaml" "${GIT}/${dir}" 'ingressClassName: (\S+)' | sort -u)"
        [ "${cls}" = nginx-internal ] && ok "A ${app}: every Ingress is nginx-internal" \
            || bad "A ${app}: ingress classes rendered: ${cls//$'\n'/,}"
    done
    ns="$(matches "${T}/apps/08-networkpolicy.yaml" "${GIT}/networkpolicy" 'kubernetes\.io/metadata\.name: (ingress-nginx[\w-]*)')"
    if grep -qx 'ingress-nginx' <<<"${ns}" || grep -q '^ERR' <<<"${ns}"; then
        bad "A netpol: a policy still admits the public controller (${ns//$'\n'/,})"
    else
        [ "$(grep -cx 'ingress-nginx-internal' <<<"${ns}")" -eq 4 ] \
            && ok "A netpol: pki, backend, frontend and the games doors all admit ingress-nginx-internal" \
            || bad "A netpol: expected 4 internal admits, got: ${ns//$'\n'/,}"
    fi

    # C. control: drop the ops from the gated apps; the render must diverge.
    C="${WORK}/control-${b}"
    mkdir -p "${C}"
    # Drop the whole Ingress entry (target, patch and op), so the control renders
    # cleanly and differs only by the missing class change.
    awk '/- target: .*kind: Ingress/ { skip = 3 } skip > 0 { skip--; next } { print }' \
        "${T}/apps/50-games.yaml" >"${C}/50-games.yaml"
    grep -v 'kubernetes.io~1metadata.name' "${T}/apps/08-networkpolicy.yaml" \
        | sed '/patch: |-$/d; /- target: .*NetworkPolicy/d' >"${C}/08-networkpolicy.yaml"
    r="$(oracle_diff "${C}/50-games.yaml" "${GIT}/games" "${T}/manifests/games")"
    case "${r}" in ERR*) r=0 ;; esac   # a render error is a broken control, not a pass
    [ "${r}" != 0 ] && ok "C control: without the op the games portal keeps the public class (diff ${r})" \
        || bad "C control: removing the games op changed nothing (the suite cannot see the bug)"
    r="$(oracle_diff "${C}/08-networkpolicy.yaml" "${GIT}/networkpolicy" "${T}/manifests/networkpolicy")"
    case "${r}" in ERR*) r=0 ;; esac
    [ "${r}" != 0 ] && ok "C control: without the ops the policies keep the public namespace (diff ${r})" \
        || bad "C control: removing the netpol ops changed nothing"

    echo "== ${b}: RELEASE_STATE=public =="
    T="$(gated_tree "${b}" public)" || { bad "${b}: public gate failed"; continue; }
    for pair in ${APPS}; do
        app="${pair%%:*}"; dir="${pair#*:}"
        # Baked dir = the git dir itself: the ops must be no-ops at the default.
        r="$(oracle_diff "${T}/apps/${app}.yaml" "${GIT}/${dir}" "${GIT}/${dir}")"
        [ "${r}" = 0 ] && ok "B ${app}: the ops leave the public render unchanged" \
            || bad "B ${app}: the public render changed (${r})"
    done
done

echo "== D. a reordered from-list fails loudly =="
R="${WORK}/reorder"
mkdir -p "${R}"
cp -r "${GIT}/networkpolicy" "${R}/networkpolicy"
python3 - "${R}/networkpolicy/tier-ingress.yaml" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().split("\n")
out, in_backend, done = [], False, False
for ln in lines:
    if ln.strip() == "namespace: hugmesh-backend":
        in_backend = True
    out.append(ln)
    if in_backend and not done and ln.strip() == "- from:":
        out.append("        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: inserted } }")
        done = True
assert done
open(p, "w").write("\n".join(out))
PY
r="$(oracle_diff "${REPO}/specs/cluster/apps/08-networkpolicy.yaml" "${R}/networkpolicy" "${R}/networkpolicy")"
case "${r}" in
    ERR*) ok "D the test op stops the render when the backend from-list moves" ;;
    *) bad "D a moved from-list rendered (${r}): an internal build would overwrite the wrong entry" ;;
esac

echo "== static =="
for b in build-x86-host-stage4.sh build-rpi5-stage4.sh; do
    f="$(extract_fn "${REPO}/${b}" gate_env_apps)"
    grep -q '08-networkpolicy.yaml' <<<"${f}" && grep -q '50-games.yaml' <<<"${f}" && grep -q '06-casdoor-games.yaml' <<<"${f}" \
        && ok "${b}: gate_env_apps rewrites the baked Applications" \
        || bad "${b}: gate_env_apps does not touch the baked Applications"
done

echo "== the entrance reaches pods on other nodes =="
# The controllers use the node's network, so no namespaceSelector matches them from another
# node. Every Ingress backend must be covered by the Calico policies instead.
r="$(python3 - "${REPO}" <<'PY'
import glob, re, sys, yaml
c = sys.argv[1] + "/specs/cluster/"
docs = lambda p: [d for d in yaml.safe_load_all(open(p)) if d]
pol = [d["spec"] for d in docs(c + "manifests/networkpolicy-edge/edge-to-web.yaml")]
named = set(re.findall(r"'([^']+)'", " ".join(s["selector"] for s in pol)))
need = set()
for p in glob.glob(c + "manifests/*/ingress.yaml"):
    for d in docs(p):
        if d["metadata"]["name"] == "casdoor-domain":   # its namespaces are made per domain
            continue
        for rule in d["spec"]["rules"]:
            need |= {x["backend"]["service"]["name"] for x in rule["http"]["paths"]}
for g in ("fe", "be"):
    v = yaml.safe_load(docs(c + f"apps/20-gateway-{g}.yaml")[0]["spec"]["source"]["helm"]["values"])
    assert v["ingress"]["enabled"]
    need.add(f"hugmesh-{g}-gateway")
print("missing:" + ",".join(sorted(need - named)) if need - named else f"covered {len(need)}")
for s in pol:
    src = s["ingress"][0]["source"]
    if len(s["ingress"]) != 1 or "created-by" not in src.get("selector", "") or src.get("namespaceSelector") != "global()":
        print("open source")
PY
)"
[ "${r}" = "covered 5" ] && ok "every Ingress backend admits the entrance nodes, and only those" || bad "entrance policies: ${r}"
grep -qE "'(casdoor|signup-gate)'" "${GIT}/networkpolicy-edge/edge-to-web.yaml" \
    && bad "the entrance nodes are let in to the main Casdoor" || ok "the main Casdoor stays closed to the entrance"

printf '\n%d passed, %d failed\n' "${P}" "${N}"
[ "${N}" -eq 0 ]
