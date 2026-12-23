#!/usr/bin/env bash
# test-games-domain-live.sh — the games realm's names follow GAMES_DOMAIN (and
# CLUSTER_DOMAIN) on the LIVE cluster, not only in the baked copy (issue #530).
#
# The defect this pins: parameterize_games_domain() and rebrand_sysroot() rewrote the
# games issuer, the issuer and portal hosts and the sign-in URLs in the BAKED
# manifests/. ArgoCD serves manifests/games and manifests/casdoor-games from git, so
# every mesh's games Casdoor minted https://id.hugmesh.games, the games BFF trusted
# it, and sign-ins went back to https://hugmesh.games, whatever the build chose.
# The fix carries those values in one-line ops on the baked apps/50-games.yaml and
# apps/06-casdoor-games.yaml (games-domain carriers in the git kustomizations).
#
# For each builder and each GAMES_DOMAIN case of test-games-two-realms.sh, this runs
# the REAL parameterize_games_domain + rebrand_sysroot over a scratch tree, then:
#   static  the ops in the baked Applications equal the baked carriers (the values
#           the builder meant), so render and intent can agree;
#   render  (kubectl/kustomize) ArgoCD's render through the baked Application equals
#           the baked copy rendered as if it were read, apart from the rebranded
#           part-of label and registry host, which are outside this change; and the issuer, hosts and
#           Casdoor origin read what the case wants;
#   control without the ops the render keeps the git literals.
# Exits 2 when it cannot render.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RENDER="${REPO}/tests/scripts/lib/idp_issuer_render.py"
MAN="${REPO}/specs/cluster/manifests"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
N=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; N=$((N + 1)); }
# shellcheck disable=SC2329  # called by the extracted builder functions
info() { :; }
# shellcheck disable=SC2329
warn() { :; }
# shellcheck disable=SC2329
banner() { :; }
extract_fn() { sed -n "/^$2() {/,/^}/p" "$1"; }

RENDERER=yes
command -v kustomize >/dev/null 2>&1 || command -v kubectl >/dev/null 2>&1 || RENDERER=no

# baked <builder> <GAMES_DOMAIN> <CLUSTER_DOMAIN> -> path of the baked cluster tree
baked() {
    local s
    s="$(mktemp -d "${WORK}/sys.XXXXXX")"
    mkdir -p "${s}/var/lib/hugmesh"
    cp -r "${REPO}/specs/cluster" "${s}/var/lib/hugmesh/cluster"
    ( SYSROOT="${s}"; GAMES_DOMAIN="$2"; CLUSTER_DOMAIN="$3"
      BRAND=hugmesh; ORG=hugmesh; BRAND_TITLE="HugMesh Systems"
      for fn in _sed_rep_escape parameterize_games_domain rebrand_sysroot; do
          eval "$(extract_fn "${REPO}/$1" "${fn}")"
      done
      parameterize_games_domain
      rebrand_sysroot ) >"${WORK}/build.log" 2>&1 || { cat "${WORK}/build.log"; return 1; }
    printf '%s\n' "${s}/var/lib/hugmesh/cluster"
}

# ops_agree <tree>: every games-domain op equals the baked carrier's default
ops_agree() {
    python3 - "$1" <<'PY'
import sys, yaml
t = sys.argv[1]
rc = 0
for app, d in (("50-games", "games"), ("06-casdoor-games", "casdoor-games")):
    a = yaml.safe_load(open(f"{t}/apps/{app}.yaml"))
    ops = {}
    for p in a["spec"]["source"]["kustomize"]["patches"]:
        if p["target"].get("name") == "games-domain":
            for o in yaml.safe_load(p["patch"]):
                ops[o["path"].split("~1", 1)[1]] = o["value"]
    k = yaml.safe_load(open(f"{t}/manifests/{d}/kustomization.yaml"))
    car = next(c for c in k["configMapGenerator"] if c["name"] == "games-domain")
    want = {kk.split("/", 1)[1]: v for kk, v in car["options"]["annotations"].items()
            if kk.startswith("platform.hugmesh.net/")}
    if ops != want:
        print(f"    {app}: ops {ops} != baked carrier {want}")
        rc = 1
sys.exit(rc)
PY
}

jfield() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); v=d
for k in sys.argv[2:]: v=(v or {}).get(k) if isinstance(v, dict) else v
print(v if isinstance(v, str) else json.dumps(v))' "$@"; }

# oracle_extra <app> <git-dir> <baked-dir> -> the diff paths other than part-of labels
# and image refs, or ERR
oracle_extra() {
    python3 "${RENDER}" oracle "$1" "$2" "$3" | python3 -c '
import json, sys
d = json.load(sys.stdin)
if d["error"]:
    print("ERR " + d["error"][:300]); sys.exit()
# Outside this change: rebrand_sysroot also moves the part-of label and the registry
# host in image refs (registry.hugmesh.net) to CLUSTER_DOMAIN in the baked copy only.
print(json.dumps([p for p in d["diff"]
                  if not p.endswith("labels.app.kubernetes.io/part-of") and not p.endswith(".image")]))'
}

strip_ops() { # in out: drop the games-domain entries from an Application
    python3 - "$1" "$2" <<'PY'
import sys, yaml
a = yaml.safe_load(open(sys.argv[1]))
k = a["spec"]["source"]["kustomize"]
k["patches"] = [p for p in k["patches"] if p["target"].get("name") != "games-domain"]
yaml.safe_dump(a, open(sys.argv[2], "w"), sort_keys=False)
PY
}

for b in build-x86-host-stage4.sh build-rpi5-stage4.sh; do
    while IFS='|' read -r gd cd gid portal; do
        tag="${b} GAMES_DOMAIN=${gd}"
        T="$(baked "${b}" "${gd}" "${cd}")" || { bad "${tag}: the builder functions did not run"; continue; }
        if ops_agree "${T}"; then ok "${tag}: the baked ops equal the values the builder meant"
        else bad "${tag}: the baked ops and the builder's values disagree"; fi
        # The shell's games origin (#470): the baked op equals the baked carrier,
        # and both say https://<portal host>.
        fo="$(python3 - "${T}" <<'PY'
import sys, yaml
t = sys.argv[1]
a = yaml.safe_load(open(f"{t}/apps/40-frontend.yaml"))
ops = [o["value"] for p in a["spec"]["source"]["kustomize"]["patches"]
       if p["target"].get("name") == "games-origin" for o in yaml.safe_load(p["patch"])]
k = yaml.safe_load(open(f"{t}/manifests/frontend/kustomization.yaml"))
car = next(c for c in k["configMapGenerator"] if c["name"] == "games-origin")
print("|".join(ops) + " " + car["options"]["annotations"]["platform.hugmesh.net/games-origin"])
PY
)"
        [ "${fo}" = "https://${portal} https://${portal}" ] \
            && ok "${tag}: the shell's games-origin op and carrier both say https://${portal}" \
            || bad "${tag}: the shell's games-origin op/carrier are '${fo}', want https://${portal} twice"
        [ "${RENDERER}" = yes ] || continue
        # No whole-render oracle for 40-frontend here: the shell's MATRIX_URL and
        # MASTODON_URL follow a CLUSTER_DOMAIN rebrand in the baked copy only (they
        # have no carrier), which is outside this change. The games origin is checked
        # on the render itself, below, and in the oracle restricted to it.
        r="$(oracle_extra "${T}/apps/40-frontend.yaml" "${MAN}/frontend" "${T}/manifests/frontend" \
             | python3 -c 'import json,sys; t=sys.stdin.read().strip()
print(t if t.startswith("ERR") else json.dumps([p for p in json.loads(t) if "HUG_GAMES_URL" in p]))')"
        [ "${r}" = "[]" ] && ok "${tag}: 40-frontend renders the games origin the builder meant" \
            || bad "${tag}: 40-frontend's games origin differs from the builder's intent at ${r}"
        j="$(python3 "${RENDER}" env "${T}/apps/40-frontend.yaml" "${MAN}/frontend")"
        g="$(jfield "${j}" env "Deployment/hugmesh-host-shell/web/HUG_GAMES_URL")"
        [ "${g}" = "https://${portal}" ] && ok "${tag}: the shell frames the games portal at https://${portal}" \
            || bad "${tag}: the shell's HUG_GAMES_URL is '${g}', want https://${portal}"
        for pair in 50-games:games 06-casdoor-games:casdoor-games; do
            app="${pair%%:*}"; dir="${pair#*:}"
            r="$(oracle_extra "${T}/apps/${app}.yaml" "${MAN}/${dir}" "${T}/manifests/${dir}")"
            [ "${r}" = "[]" ] && ok "${tag}: ${app} renders what the builder meant" \
                || bad "${tag}: ${app} render differs from the builder's intent at ${r}"
        done
        j="$(python3 "${RENDER}" env "${T}/apps/50-games.yaml" "${MAN}/games")"
        iss="$(jfield "${j}" env "Deployment/hugmesh-games/games/CASDOOR_ISSUER_URI")"
        [ "${iss}" = "https://${gid}" ] && ok "${tag}: the games BFF trusts https://${gid}" \
            || bad "${tag}: the games BFF trusts '${iss}', want https://${gid}"
        h="$(jfield "$(python3 "${RENDER}" match "${T}/apps/50-games.yaml" "${MAN}/games" '(?m)^\s*- host: (\S+)$')" matches)"
        [ "${h}" = "[\"${portal}\"]" ] && ok "${tag}: the portal Ingress serves ${portal}" \
            || bad "${tag}: the portal Ingress hosts are ${h}, want [\"${portal}\"]"
        o="$(jfield "$(python3 "${RENDER}" match "${T}/apps/06-casdoor-games.yaml" "${MAN}/casdoor-games" 'origin = "([^"]*)"')" matches)"
        [ "${o}" = "[\"https://${gid}\"]" ] && ok "${tag}: the games Casdoor mints https://${gid}" \
            || bad "${tag}: the games Casdoor origin is ${o}, want https://${gid}"
        h="$(jfield "$(python3 "${RENDER}" match "${T}/apps/06-casdoor-games.yaml" "${MAN}/casdoor-games" '(?m)^\s*- host: (\S+)$')" matches)"
        [ "${h}" = "[\"${gid}\"]" ] && ok "${tag}: the issuer Ingress serves ${gid}" \
            || bad "${tag}: the issuer Ingress hosts are ${h}, want [\"${gid}\"]"
        if [ "${gid}" != id.hugmesh.games ]; then
            strip_ops "${T}/apps/06-casdoor-games.yaml" "${WORK}/06-stripped.yaml"
            r="$(oracle_extra "${WORK}/06-stripped.yaml" "${MAN}/casdoor-games" "${T}/manifests/casdoor-games")"
            case "${r}" in "[]"|ERR*) bad "${tag}: control: without the ops the casdoor-games render did not diverge (${r})" ;;
                *) ok "${tag}: control: without the ops the casdoor-games render keeps the git literals" ;; esac
        fi
    done <<'CASES'
games.hugmesh.net|hugmesh.net|games-id.hugmesh.net|games.hugmesh.net
games.acme.example|acme.example|games-id.acme.example|games.acme.example
acme.games|acme.example|id.acme.games|acme.games
hugmesh.games|hugmesh.net|id.hugmesh.games|hugmesh.games
CASES
done

if [ "${RENDERER}" = yes ]; then
    r="$(oracle_extra "${REPO}/specs/cluster/apps/40-frontend.yaml" "${MAN}/frontend" "${MAN}/frontend")"
    [ "${r}" = "[]" ] && ok "the shipped 40-frontend renders git unchanged" \
        || bad "the shipped 40-frontend changes the git render at ${r}"
    c="$(python3 "${RENDER}" count "${REPO}/specs/cluster/apps/40-frontend.yaml" "${MAN}/frontend" "games-origin" "platform.hugmesh.net/games-origin")"
    [ "$(python3 -c 'import json,sys; print(sum(json.loads(sys.argv[1])["counts"].values()))' "${c}")" = 0 ] \
        && ok "40-frontend: the games-origin carrier is not emitted" \
        || bad "40-frontend: the games-origin carrier reaches the render: ${c}"
    for pair in 50-games:games 06-casdoor-games:casdoor-games; do
        app="${pair%%:*}"; dir="${pair#*:}"
        r="$(oracle_extra "${REPO}/specs/cluster/apps/${app}.yaml" "${MAN}/${dir}" "${MAN}/${dir}")"
        [ "${r}" = "[]" ] && ok "the shipped ${app} renders git unchanged" \
            || bad "the shipped ${app} changes the git render at ${r}"
        c="$(python3 "${RENDER}" count "${REPO}/specs/cluster/apps/${app}.yaml" "${MAN}/${dir}" "games-domain" "platform.hugmesh.net/games-")"
        [ "$(python3 -c 'import json,sys; print(sum(json.loads(sys.argv[1])["counts"].values()))' "${c}")" = 0 ] \
            && ok "${app}: the games-domain carrier is not emitted" \
            || bad "${app}: the games-domain carrier reaches the render: ${c}"
    done
else
    echo "FATAL: needs kustomize or kubectl to render what ArgoCD renders" >&2
    printf '\n%d passed, %d failed (render part not run)\n' "${P}" "${N}"
    exit 2
fi

printf '\n%d passed, %d failed\n' "${P}" "${N}"
[ "${N}" -eq 0 ]
