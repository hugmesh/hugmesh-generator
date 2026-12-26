#!/usr/bin/env bash
# test-page-editors.sh — the page editors' GitHub repositories reach a new mesh
# (hugmesh-generator#1609, phase 1: "setup seeds the editors").
#
# What is pinned, by EXECUTING scripts/_page-editors-lib.sh over a scratch copy of
# specs/cluster/apps and the four builders that bake a cluster tree with --print-plan
# (no root, no network, no cluster):
#   A. no flag: the baked apps/31-admin-bff-api.yaml is byte-identical, and a client image
#      with no tree is a no-op;
#   B. every malformed value is refused with a --page-editors message: no owner, a bad
#      owner or repository name, three repositories, an empty settings repository, the
#      flag twice, a missing value; {domain} is accepted;
#   C. the render writes ONE patch, for the git-empty admin-bff-contentedit-seed ConfigMap,
#      that adds exactly the admin service's three settings (two without a settings repo);
#      nothing else in 31 changes; it sits beside the favicon seed patch when both run;
#   D. refusals write nothing: a missing 31, a 31 with no `patches:` line to extend;
#   E. git: the seed ConfigMap ships with no keys and is a resource; the Deployment imports
#      the optional volume it mounts as a Spring config tree, and still reads the operator's
#      own admin-bff-contentedit ConfigMap and token secret as environment variables (which
#      Spring ranks above a config tree);
#   F. the four builders take the flag (PLAN_PAGE_EDITORS in --print-plan, nothing without
#      it, a bad value refused), document it, and call the render after rebrand_sysroot;
#      the six builders with no cluster tree do not take it;
#   G. the Studio emits --page-editors for mesh node images of those four builders only.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${REPO}/scripts/_page-editors-lib.sh"
FAV_LIB="${REPO}/scripts/_domain-favicon-lib.sh"
ADMIN_REL="apps/31-admin-bff-api.yaml"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
F=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; F=$((F + 1)); }

# render NAME [VALUE] -> rc; the tree is ${WORK}/NAME, output in ${WORK}/NAME.out
render() {
    local name="$1"; shift
    rm -rf "${WORK:?}/${name}"
    mkdir -p "${WORK}/${name}"
    cp -r "${REPO}/specs/cluster/apps" "${WORK}/${name}/apps"
    ( set -u
      err()  { echo "ERR $*" >&2; }
      info() { echo "INFO $*"; }
      # shellcheck disable=SC1090
      . "${LIB}"
      for s in "$@"; do page_editors_add "${s}"; done
      page_editors_render "${WORK}/${name}" ) > "${WORK}/${name}.out" 2>&1
}
unchanged() { cmp -s "${REPO}/specs/cluster/${ADMIN_REL}" "${WORK}/$1/${ADMIN_REL}"; }

echo "== --page-editors: the page editors' repositories (#1609) =="

# ── A ─────────────────────────────────────────────────────────────────────────────
render a0; rc=$?
{ [ "${rc}" -eq 0 ] && unchanged a0; } && ok "A no flag: the baked 31 is byte-identical" \
    || bad "A no flag changed 31 or failed (rc=${rc})"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; page_editors_add "acme/pages"
  page_editors_render "${WORK}/no-such-tree" ) >/dev/null 2>&1; rc=$?
{ [ "${rc}" -eq 0 ] && [ ! -e "${WORK}/no-such-tree" ]; } && ok "A a client image with no cluster tree: nothing written, no error" \
    || bad "A no-tree case: rc=${rc}"

# ── B ─────────────────────────────────────────────────────────────────────────────
refused() {  # refused LABEL VALUE... : the add must exit 1 with a --page-editors message
    local label="$1" out rc; shift
    out="$( ( err() { echo "ERR $*"; }; . "${LIB}"; for s in "$@"; do page_editors_add "${s}"; done; echo ACCEPTED ) 2>&1 )"; rc=$?
    if [ "${rc}" -ne 0 ] && [[ "${out}" == *"ERR --page-editors"* ]] && [[ "${out}" != *ACCEPTED* ]]; then
        ok "B refused: ${label}"
    else
        bad "B not refused: ${label} (rc=${rc}): ${out}"
    fi
}
refused "a missing value" ""
refused "no owner" "pages"
refused "an empty owner" "/pages"
refused "an owner with a trailing hyphen" "acme-/pages"
refused "an owner over 39 characters" "$(printf 'a%.0s' $(seq 1 40))/pages"
refused "a repository with a space" "acme/my pages"
refused "a repository with a quote" 'acme/pa"ges'
refused "a repository that is '..'" "acme/.."
refused "a nested path" "acme/pages/extra"
refused "three repositories" "acme/a,acme/b,acme/c"
refused "an empty settings repository" "acme/pages,"
refused "a bad settings repository" "acme/pages,acme/ba d"
refused "the flag twice" "acme/a" "acme/b"
( err() { echo "ERR $*" >&2; exit 1; }; . "${LIB}"; page_editors_add "Acme-Org/hugmesh-host-shell-{domain},Acme-Org/gitops.v2_x" ) >/dev/null 2>&1 \
    && ok "B accepted: {domain}, mixed case, '.', '_' and '-'" \
    || bad "B a valid value was refused"

# ── C ─────────────────────────────────────────────────────────────────────────────
seed_check() {  # seed_check TREE PAGES [SETTINGS]
    python3 - "$1/${ADMIN_REL}" "${REPO}/specs/cluster/manifests/admin-bff-api/contentedit-seed.yaml" "${@:2}" <<'PY'
import copy, sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
cm = yaml.safe_load(open(sys.argv[2]))
pages = sys.argv[3]
settings = sys.argv[4] if len(sys.argv) > 4 else ""
patches = app["spec"]["source"]["kustomize"]["patches"]
mine = [p for p in patches if p["target"].get("name") == "admin-bff-contentedit-seed"]
assert len(mine) == 1, mine
assert mine[0]["target"] == {"version": "v1", "kind": "ConfigMap", "name": "admin-bff-contentedit-seed"}, mine[0]["target"]
ops = yaml.safe_load(mine[0]["patch"])
assert len(ops) == 1 and ops[0]["op"] == "add" and ops[0]["path"] == "/data", ops
out = copy.deepcopy(cm)
out["data"] = ops[0]["value"]
want = {"app.contentedit.mode": "pull-request", "app.contentedit.pages.repo": pages}
if settings:
    want["app.contentedit.attributes.repo"] = settings
assert out["data"] == want, out["data"]
assert list(out["data"]) == list(want), list(out["data"])
assert "data" not in cm, cm
assert any(p["target"].get("name") == "idp-trust" for p in patches)
PY
}
render c "acme/hugmesh-host-shell-{domain},acme/gitops"; rc=$?
if [ "${rc}" -eq 0 ] && [ -f "${WORK}/c/${ADMIN_REL}" ]; then
    seed_check "${WORK}/c" "acme/hugmesh-host-shell-{domain}" "acme/gitops" \
        && ok "C one patch fills the seed ConfigMap with the three settings" \
        || bad "C the seed patch is wrong (see above)"
    if diff <(cat "${REPO}/specs/cluster/${ADMIN_REL}") \
            <(awk '/^        # Written by the builder from --page-editors \(#1609\)/ {skip=5} skip>0 {skip--; next} {print}' "${WORK}/c/${ADMIN_REL}") >/dev/null; then
        ok "C only the inserted patch changed; the rest of 31 is byte-identical"
    else
        bad "C the render changed more of 31 than its one inserted patch"
    fi
    grep -q "INFO Rendered the page editors' repositories into the admin-bff's editor seed (acme/hugmesh-host-shell-{domain}, acme/gitops)" "${WORK}/c.out" \
        && ok "C the build log names the repositories" || bad "C no log line: $(cat "${WORK}/c.out")"
else
    bad "C the render failed (rc=${rc}): $(cat "${WORK}/c.out")"
fi
render c2 "acme/pages"; rc=$?
{ [ "${rc}" -eq 0 ] && seed_check "${WORK}/c2" "acme/pages"; } \
    && ok "C no settings repository: only the mode and the pages repository" \
    || bad "C the pages-only seed is wrong (rc=${rc})"
PNG="data:image/png;base64,$(printf '\x89PNG\r\n\x1a\n0000000000' | base64 | tr -d '\n')"
rm -rf "${WORK:?}/both"; mkdir -p "${WORK}/both"; cp -r "${REPO}/specs/cluster/apps" "${WORK}/both/apps"
( set -u; err() { echo "ERR $*" >&2; }; . "${FAV_LIB}"; . "${LIB}"
  domain_favicon_add "acme.example=${PNG}"; page_editors_add "acme/pages"
  domain_favicon_render "${WORK}/both"
  page_editors_render "${WORK}/both" ) > "${WORK}/both.out" 2>&1; rc=$?
if [ "${rc}" -eq 0 ] && python3 - "${WORK}/both/${ADMIN_REL}" <<'PY'
import sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
names = [p["target"].get("name") for p in app["spec"]["source"]["kustomize"]["patches"]]
assert names.count("admin-bff-domain-favicon-seed") == 1, names
assert names.count("admin-bff-contentedit-seed") == 1, names
PY
then ok "C with --domain-favicon too: both seed patches sit side by side"
else bad "C the favicon and editor seeds do not combine (rc=${rc}): $(cat "${WORK}/both.out")"
fi

# ── D ─────────────────────────────────────────────────────────────────────────────
rm -rf "${WORK:?}/d2"; mkdir -p "${WORK}/d2/apps"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; page_editors_add "acme/pages"
  page_editors_render "${WORK}/d2" ) > "${WORK}/d2.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -q "has no apps/31-admin-bff-api.yaml" "${WORK}/d2.out"; } \
    && ok "D a baked tree with no 31 is refused" || bad "D a missing 31 was not refused (rc=${rc})"
rm -rf "${WORK:?}/d3"; mkdir -p "${WORK}/d3"; cp -r "${REPO}/specs/cluster/apps" "${WORK}/d3/apps"
sed -i 's/^      patches:$/      patchez:/' "${WORK}/d3/${ADMIN_REL}"; cp "${WORK}/d3/${ADMIN_REL}" "${WORK}/d3.before"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; page_editors_add "acme/pages"
  page_editors_render "${WORK}/d3" ) > "${WORK}/d3.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && cmp -s "${WORK}/d3.before" "${WORK}/d3/${ADMIN_REL}"; } \
    && ok "D a 31 with no patches: line is refused and left as it was" || bad "D the no-patches 31 was not refused (rc=${rc})"

# ── E ─────────────────────────────────────────────────────────────────────────────
python3 - "${REPO}/specs/cluster/manifests/admin-bff-api" <<'PY' \
    && ok "E git: the seed has no keys, is a resource, is imported as a config tree, and the operator's own settings still win" \
    || bad "E the git side of the seed is wrong (see above)"
import os, sys, yaml
d = sys.argv[1]
cm = yaml.safe_load(open(os.path.join(d, "contentedit-seed.yaml")))
assert cm["kind"] == "ConfigMap" and cm["metadata"]["name"] == "admin-bff-contentedit-seed", cm
assert not cm.get("data") and not cm.get("binaryData"), cm
k = yaml.safe_load(open(os.path.join(d, "kustomization.yaml")))
assert "contentedit-seed.yaml" in k["resources"], k["resources"]
dep = yaml.safe_load(open(os.path.join(d, "deployment.yaml")))
spec = dep["spec"]["template"]["spec"]
c = [c for c in spec["containers"] if c["name"] == "hugmesh-admin-bff-api"][0]
env = {e["name"]: e for e in c["env"]}
imp = env["SPRING_CONFIG_IMPORT"]["value"]
prefix = "optional:configtree:"
assert imp.startswith(prefix) and imp.endswith("/"), imp
path = imp[len(prefix):].rstrip("/")
mounts = {m["name"]: m for m in c["volumeMounts"]}
assert mounts["contentedit-seed"]["mountPath"] == path and mounts["contentedit-seed"]["readOnly"], mounts
vol = {v["name"]: v for v in spec["volumes"]}["contentedit-seed"]
assert vol["configMap"]["name"] == "admin-bff-contentedit-seed", vol
assert vol["configMap"]["optional"] is True, vol
assert "items" not in vol["configMap"], vol      # every key becomes a file named after it
# the hand-made way is untouched: env vars, which Spring ranks above a config tree
for name, ref in (("APP_CONTENTEDIT_MODE", "admin-bff-contentedit"),
                  ("APP_CONTENTEDIT_PAGES_REPO", "admin-bff-contentedit"),
                  ("APP_CONTENTEDIT_ATTRIBUTES_REPO", "admin-bff-contentedit")):
    assert env[name]["valueFrom"]["configMapKeyRef"]["name"] == ref, env[name]
    assert env[name]["valueFrom"]["configMapKeyRef"]["optional"] is True, env[name]
tok = env["APP_CONTENTEDIT_GITHUB_TOKEN"]["valueFrom"]["secretKeyRef"]
assert tok["name"] == "admin-bff-contentedit-token" and tok["optional"] is True, tok
# no other config import anywhere in the container (one import, or a later one replaces it)
assert sum(1 for e in c["env"] if e["name"] == "SPRING_CONFIG_IMPORT") == 1
PY

# ── F ─────────────────────────────────────────────────────────────────────────────
TREE_BUILDERS="build-x86-host-stage4.sh build-rpi5-stage4.sh build-orangepi5-stage4.sh build-orangepi4-lts-stage4.sh"
mkdir -p "${WORK}/cwd"
plan() {  # plan BUILDER ARGS... -> OUT, RC
    local b="$1"; shift
    OUT="$(cd "${WORK}/cwd" && timeout 120 bash "${REPO}/${b}" -w "${WORK}/w" "$@" --print-plan 2>&1)"; RC=$?
    printf '%s\n' "${OUT}" > "${WORK}/plan.txt"
}
for b in ${TREE_BUILDERS}; do
    n="${b#build-}"; n="${n%-stage4.sh}"
    X=(); [ "${b}" = build-x86-host-stage4.sh ] && X=(--role backend)
    plan "${b}" "${X[@]}"
    if [ "${RC}" -eq 0 ] && ! grep -q '^PLAN_PAGE_EDITORS=' "${WORK}/plan.txt"; then
        ok "F ${n}: no flag -> no PLAN_PAGE_EDITORS line"
    else
        bad "F ${n}: the no-flag plan failed or names repositories (rc=${RC})"
    fi
    plan "${b}" "${X[@]}" --page-editors "acme/shell-{domain},acme/gitops"
    if [ "${RC}" -eq 0 ] && grep -qx 'PLAN_PAGE_EDITORS=acme/shell-{domain},acme/gitops' "${WORK}/plan.txt"; then
        ok "F ${n}: --page-editors is taken into the plan"
    else
        bad "F ${n}: --page-editors not in the plan (rc=${RC}): $(tail -1 "${WORK}/plan.txt")"
    fi
    plan "${b}" "${X[@]}" --page-editors "acme"
    { [ "${RC}" -ne 0 ] && grep -q -- "--page-editors: 'acme' is not a GitHub" "${WORK}/plan.txt"; } \
        && ok "F ${n}: a bad value is refused before the build" || bad "F ${n}: a bad value was not refused (rc=${RC})"
    grep -q -- '--page-editors O' "${REPO}/${b}" && ok "F ${n}: --help documents the flag" \
        || bad "F ${n}: no --page-editors in the usage text"
    python3 - "${REPO}/${b}" <<'PY' && ok "F ${n}: the render runs after rebrand_sysroot, beside the favicon seed" \
        || bad "F ${n}: the render call is missing or before rebrand_sysroot"
import re, sys
lines = [l.split("#", 1)[0] for l in open(sys.argv[1])]
def first(pat):
    return next(i for i, l in enumerate(lines) if re.search(pat, l))
re_brand = first(r"^\s*rebrand_sysroot\b")
fav = first(r'^\s*domain_favicon_render "\$\{SYSROOT\}/var/lib/hugmesh/cluster"\s*$')
pe = first(r'^\s*page_editors_render "\$\{SYSROOT\}/var/lib/hugmesh/cluster"\s*$')
assert re_brand < fav < pe, (re_brand, fav, pe)
assert any(re.search(r'source "\$\{SCRIPT_DIR\}/scripts/_page-editors-lib.sh"', l) for l in lines)
PY
done
for b in "${REPO}"/build-*-stage4.sh; do
    b="$(basename "${b}")"
    case " ${TREE_BUILDERS} " in *" ${b} "*) continue ;; esac
    if grep -q -- '--page-editors)' "${REPO}/${b}"; then
        bad "F ${b}: a builder with no cluster tree parses --page-editors"
    else
        ok "F ${b}: no cluster tree, no --page-editors"
    fi
done

# ── G ─────────────────────────────────────────────────────────────────────────────
if PYTHONPATH="${REPO}/studio" python3 - <<'PY'
from hugmesh_studio.core.config import ImageConfig
pe = {"org": "acme", "pages_repo": "shell-{domain}", "settings_repo": "gitops"}
def flags(**kw):
    a = ImageConfig(**kw)._page_editors_args()
    return a
base = dict(mode="mesh", role="backend", page_editors=pe)
for plat in ("x86", "rpi5", "orangepi5", "orangepi4-lts"):
    assert flags(platform=plat, **base) == ["--page-editors", "acme/shell-{domain},acme/gitops"], plat
assert flags(platform="x86", **{**base, "role": "laptop"}) == []           # client image
assert flags(platform="orangepi5", **{**base, "role": "orangepi5-desktop"}) == []
assert flags(platform="frite", **{**base, "role": "desktop"}) == []
assert flags(platform="x86", **{**base, "mode": "cloud"}) == []
assert flags(platform="x86", mode="mesh", role="backend") == []            # off: no flag
assert flags(platform="x86", **{**base, "page_editors": {"org": "acme"}}) == []   # incomplete
assert flags(platform="x86", **{**base, "page_editors": {"org": "acme", "pages_repo": "p"}}) \
    == ["--page-editors", "acme/p"]
args = ImageConfig(platform="x86", **base).to_cli_args()
assert args[args.index("--page-editors") + 1] == "acme/shell-{domain},acme/gitops"
PY
then ok "G the Studio emits --page-editors for mesh node images of the four builders only"
else bad "G the Studio's --page-editors emission is wrong (see the traceback above)"
fi

echo "page-editors: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
