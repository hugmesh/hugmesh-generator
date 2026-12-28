#!/usr/bin/env bash
# test-home-domain.sh — home and building management for one domain
# (hugmesh-generator#1643: "turn home management on for one domain").
#
# What is pinned, by EXECUTING scripts/_home-domain-lib.sh over a scratch copy of
# specs/cluster/apps and the two builders whose build gate offers `home` (x86, rpi5)
# with --print-plan (no root, no network, no cluster):
#   A. no flag: the baked apps/39c-home-bff-api.yaml is byte-identical, and a client
#      image with no tree is a no-op;
#   B. every malformed value is refused with a --home-domain message: a missing value,
#      a single label, uppercase, a scheme, a port, a path, a second --home-domain;
#   C. the render writes ONE patch, for the git-empty home-bff-host-domain ConfigMap,
#      whose ops give it exactly `domain: <domain>`; nothing else in 39c changes;
#   D. refusals write nothing: a missing 39c, a 39c with no `patches:` line to extend;
#   E. git: the ConfigMap ships with no keys and is a resource, and the home BFF reads
#      key `domain` as HOME_HOST_DOMAIN from it, optionally;
#   F. the two builders take the flag (PLAN_HOME_DOMAIN in --print-plan, nothing
#      without it), refuse it when the home service is not selected, drop it with a
#      warning on a client role, document it, and call the render after rebrand_sysroot;
#      no other builder parses it;
#   G. the Studio: a domain that ticks `home` emits --home-domain and switches the
#      service on for mesh node images of x86 and rpi5 only; two domains are refused by
#      name at the image build gate; no tick changes nothing.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${REPO}/scripts/_home-domain-lib.sh"
APP_REL="apps/39c-home-bff-api.yaml"
CM="${REPO}/specs/cluster/manifests/home-bff-api/host-domain.yaml"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
F=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; F=$((F + 1)); }

# render NAME [DOMAIN] -> rc; the tree is ${WORK}/NAME, output in ${WORK}/NAME.out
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
      for s in "$@"; do home_domain_add "${s}"; done
      home_domain_render "${WORK}/${name}" ) > "${WORK}/${name}.out" 2>&1
}
unchanged() { cmp -s "${REPO}/specs/cluster/${APP_REL}" "${WORK}/$1/${APP_REL}"; }

echo "== --home-domain: home and building management for one domain (#1643) =="

# ── A ─────────────────────────────────────────────────────────────────────────────
render a0; rc=$?
{ [ "${rc}" -eq 0 ] && unchanged a0; } && ok "A no flag: the baked 39c is byte-identical" \
    || bad "A no flag changed 39c or failed (rc=${rc})"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; home_domain_add "shop.example"
  home_domain_render "${WORK}/no-such-tree" ) >/dev/null 2>&1; rc=$?
{ [ "${rc}" -eq 0 ] && [ ! -e "${WORK}/no-such-tree" ]; } && ok "A a client image with no cluster tree: nothing written, no error" \
    || bad "A no-tree case: rc=${rc}"

# ── B ─────────────────────────────────────────────────────────────────────────────
refused() {  # refused LABEL VALUE... : the add must exit 1 with a --home-domain message
    local label="$1" out rc; shift
    out="$( ( err() { echo "ERR $*"; }; . "${LIB}"; for s in "$@"; do home_domain_add "${s}"; done; echo ACCEPTED ) 2>&1 )"; rc=$?
    if [ "${rc}" -ne 0 ] && [[ "${out}" == *"ERR --home-domain"* ]] && [[ "${out}" != *ACCEPTED* ]]; then
        ok "B refused: ${label}"
    else
        bad "B not refused: ${label} (rc=${rc}): ${out}"
    fi
}
refused "a missing value" ""
refused "a single label" "shop"
refused "uppercase" "Shop.example"
refused "a scheme" "https://shop.example"
refused "a port" "shop.example:443"
refused "a path" "shop.example/building"
refused "a leading hyphen" "-shop.example"
refused "an empty label" "shop..example"
refused "a second --home-domain" "shop.example" "blog.example"
( err() { echo "ERR $*" >&2; exit 1; }; . "${LIB}"; home_domain_add "building.shop-1.example" ) >/dev/null 2>&1 \
    && ok "B accepted: a three-label name with a digit and a hyphen" \
    || bad "B a valid name was refused"

# ── C ─────────────────────────────────────────────────────────────────────────────
render c "shop.example"; rc=$?
if [ "${rc}" -eq 0 ] && [ -f "${WORK}/c/${APP_REL}" ]; then
    python3 - "${WORK}/c/${APP_REL}" "${REPO}/specs/cluster/${APP_REL}" "${CM}" <<'PY' \
        && ok "C one patch gives the ConfigMap exactly domain: shop.example; nothing else in 39c changes" \
        || bad "C the host-domain patch is wrong (see above)"
import copy, sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
orig = yaml.safe_load(open(sys.argv[2]))
cm = yaml.safe_load(open(sys.argv[3]))
patches = app["spec"]["source"]["kustomize"]["patches"]
mine = [p for p in patches if p["target"].get("name") == "home-bff-host-domain"]
assert len(mine) == 1, mine
assert mine[0]["target"] == {"version": "v1", "kind": "ConfigMap", "name": "home-bff-host-domain"}, mine[0]["target"]
ops = yaml.safe_load(mine[0]["patch"])
assert ops == [{"op": "add", "path": "/data", "value": {"domain": "shop.example"}}], ops
out = copy.deepcopy(cm)
out["data"] = ops[0]["value"]
assert out["data"] == {"domain": "shop.example"}
rest = [p for p in patches if p["target"].get("name") != "home-bff-host-domain"]
assert rest == orig["spec"]["source"]["kustomize"]["patches"], "other patches changed"
app["spec"]["source"]["kustomize"]["patches"] = rest
assert app == orig, "something besides the patch list changed"
PY
else
    bad "C the render failed (rc=${rc}): $(cat "${WORK}/c.out")"
fi

# ── D ─────────────────────────────────────────────────────────────────────────────
mkdir -p "${WORK}/d1/apps"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; home_domain_add "shop.example"; home_domain_render "${WORK}/d1" ) >"${WORK}/d1.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -q 'ERR --home-domain: the baked tree has no apps/39c' "${WORK}/d1.out" && [ ! -e "${WORK}/d1/${APP_REL}" ]; } \
    && ok "D a tree with no 39c (home pruned) is refused and nothing is written" || bad "D missing 39c: rc=${rc} $(cat "${WORK}/d1.out")"
mkdir -p "${WORK}/d2/apps"
grep -v '^      patches:$' "${REPO}/specs/cluster/${APP_REL}" > "${WORK}/d2/${APP_REL}"
cp "${WORK}/d2/${APP_REL}" "${WORK}/d2.before"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; home_domain_add "shop.example"; home_domain_render "${WORK}/d2" ) >"${WORK}/d2.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -q "no longer carries exactly one" "${WORK}/d2.out" && cmp -s "${WORK}/d2.before" "${WORK}/d2/${APP_REL}"; } \
    && ok "D a 39c with no patches: line is refused and left as it was" || bad "D no patches line: rc=${rc}"

# ── E ─────────────────────────────────────────────────────────────────────────────
python3 - "${CM}" "${REPO}/specs/cluster/manifests/home-bff-api/kustomization.yaml" \
    "${REPO}/specs/cluster/manifests/home-bff-api/deployment.yaml" <<'PY' \
    && ok "E git: the ConfigMap has no keys and is a resource; the BFF reads domain as HOME_HOST_DOMAIN, optionally" \
    || bad "E the git wiring is wrong (see above)"
import sys, yaml
cm = yaml.safe_load(open(sys.argv[1]))
assert cm["kind"] == "ConfigMap" and cm["metadata"]["name"] == "home-bff-host-domain", cm
assert "data" not in cm and "binaryData" not in cm, "the git copy must stay empty"
k = yaml.safe_load(open(sys.argv[2]))
assert "host-domain.yaml" in k["resources"], k["resources"]
docs = [d for d in yaml.safe_load_all(open(sys.argv[3])) if d and d.get("kind") == "Deployment"]
env = [e for c in docs[0]["spec"]["template"]["spec"]["containers"] for e in c.get("env", [])
       if e["name"] == "HOME_HOST_DOMAIN"]
assert len(env) == 1, env
ref = env[0]["valueFrom"]["configMapKeyRef"]
assert ref == {"name": "home-bff-host-domain", "key": "domain", "optional": True}, ref
PY

# ── F ─────────────────────────────────────────────────────────────────────────────
HOME_BUILDERS="build-x86-host-stage4.sh build-rpi5-stage4.sh"
mkdir -p "${WORK}/cwd"
plan() {  # plan BUILDER ARGS... -> OUT, RC
    local b="$1"; shift
    OUT="$(cd "${WORK}/cwd" && timeout 120 bash "${REPO}/${b}" -w "${WORK}/w" "$@" --print-plan 2>&1)"; RC=$?
    printf '%s\n' "${OUT}" > "${WORK}/plan.txt"
}
for b in ${HOME_BUILDERS}; do
    n="${b#build-}"; n="${n%-stage4.sh}"
    X=(); C=(--role desktop); [ "${b}" = build-x86-host-stage4.sh ] && X=(--role backend)
    plan "${b}" "${X[@]}"
    { [ "${RC}" -eq 0 ] && ! grep -q '^PLAN_HOME_DOMAIN=' "${WORK}/plan.txt"; } \
        && ok "F ${n}: no flag -> no PLAN_HOME_DOMAIN line" || bad "F ${n}: the no-flag plan failed or names a domain (rc=${RC})"
    plan "${b}" "${X[@]}" --optional-services "akkoma home" --home-domain shop.example
    { [ "${RC}" -eq 0 ] && grep -qx 'PLAN_HOME_DOMAIN=shop.example' "${WORK}/plan.txt"; } \
        && ok "F ${n}: --home-domain with the home service is in the plan" \
        || bad "F ${n}: --home-domain not in the plan (rc=${RC}): $(tail -1 "${WORK}/plan.txt")"
    plan "${b}" "${X[@]}" --all-services --home-domain shop.example
    { [ "${RC}" -eq 0 ] && grep -qx 'PLAN_HOME_DOMAIN=shop.example' "${WORK}/plan.txt"; } \
        && ok "F ${n}: --all-services holds the home service" || bad "F ${n}: --all-services + --home-domain failed (rc=${RC})"
    plan "${b}" "${X[@]}" --home-domain shop.example
    { [ "${RC}" -ne 0 ] && grep -q -- "--home-domain shop.example: the home service is not selected" "${WORK}/plan.txt"; } \
        && ok "F ${n}: without the home service the flag is refused before the build" \
        || bad "F ${n}: no refusal without the home service (rc=${RC})"
    plan "${b}" "${X[@]}" --optional-services home --home-domain "Shop.example"
    { [ "${RC}" -ne 0 ] && grep -q -- "--home-domain 'Shop.example' is not a domain name" "${WORK}/plan.txt"; } \
        && ok "F ${n}: a bad name is refused before the build" || bad "F ${n}: a bad name was not refused (rc=${RC})"
    plan "${b}" "${C[@]}" --optional-services home --home-domain shop.example
    { [ "${RC}" -eq 0 ] && ! grep -q '^PLAN_HOME_DOMAIN=' "${WORK}/plan.txt" \
        && grep -q -- "--home-domain shop.example on CLIENT role" "${WORK}/plan.txt"; } \
        && ok "F ${n}: a desktop image drops it with a warning" || bad "F ${n}: the desktop case is wrong (rc=${RC})"
    grep -q -- '--home-domain' "${REPO}/${b}" && grep -q 'Home and building management\|home and building management is for' "${REPO}/${b}" \
        && ok "F ${n}: --help documents the flag" || bad "F ${n}: no --home-domain in the usage text"
    python3 - "${REPO}/${b}" <<'PY' && ok "F ${n}: the check runs before the plan, the render after rebrand_sysroot" \
        || bad "F ${n}: the check or render call is missing or misplaced"
import re, sys
lines = [l.split("#", 1)[0] for l in open(sys.argv[1])]
def first(pat):
    return next(i for i, l in enumerate(lines) if re.search(pat, l))
check = first(r"^\s*home_domain_check\s*$")
plan = first(r"^\s*home_domain_plan_line\b")
re_brand = first(r"^\s*rebrand_sysroot\b")
render = first(r'^\s*home_domain_render "\$\{SYSROOT\}/var/lib/hugmesh/cluster"\s*$')
assert check < plan and re_brand < render, (check, plan, re_brand, render)
assert any(re.search(r'source "\$\{SCRIPT_DIR\}/scripts/_home-domain-lib.sh"', l) for l in lines)
PY
done
for b in "${REPO}"/build-*-stage4.sh; do
    b="$(basename "${b}")"
    case " ${HOME_BUILDERS} " in *" ${b} "*) continue ;; esac
    if grep -q -- '--home-domain)' "${REPO}/${b}"; then
        bad "F ${b}: a builder whose gate does not offer home parses --home-domain"
    else
        ok "F ${b}: no home service, no --home-domain"
    fi
done

# ── G ─────────────────────────────────────────────────────────────────────────────
if PYTHONPATH="${REPO}/studio" python3 - <<'PY'
from hugmesh_studio.core.config import Domain, ImageConfig
from hugmesh_studio.core import domain_services as ds

def cfg(**kw):
    base = dict(mode="mesh", platform="x86", role="backend", cluster_domain="own.example",
                domains=[Domain(name="shop.example", optional_services=["home"]),
                         Domain(name="blog.example", optional_services=["akkoma"])])
    base.update(kw)
    return ImageConfig(**base)

def flag(c):
    a = c.to_cli_args()
    return a[a.index("--home-domain") + 1] if "--home-domain" in a else None

def services(c):
    a = c.to_cli_args()
    return a[a.index("--optional-services") + 1].split() if "--optional-services" in a else None

for plat, role in (("x86", "backend"), ("x86", "omnibus"), ("rpi5", "generic")):
    c = cfg(platform=plat, role=role)
    assert flag(c) == "shop.example", (plat, role, flag(c))
    assert services(c) == ["akkoma", "tuwunel", "phpbb", "home"], (plat, services(c))
# an explicit list gains home; an explicit none becomes just home; all already holds it
assert services(cfg(optional_services=["tube"])) == ["tube", "home"]
assert services(cfg(optional_services=["none"])) == ["home"]
assert "--all-services" in cfg(optional_services=["all"]).to_cli_args()
assert flag(cfg(optional_services=["all"])) == "shop.example"
# the own domain's page counts too
c = cfg(cluster_domain_services=["home"], domains=[])
assert flag(c) == "own.example", flag(c)
# images that take no --home-domain
assert flag(cfg(role="laptop")) is None
assert flag(cfg(platform="orangepi5", role="orangepi5-generic")) is None
assert flag(cfg(mode="cloud")) is None
# no tick: nothing changes
plain = cfg(domains=[Domain(name="shop.example")])
assert flag(plain) is None and services(plain) is None, plain.to_cli_args()
# two domains: no flag, and the image build gate names both
two = cfg(domains=[Domain(name="shop.example", optional_services=["home"]),
                   Domain(name="blog.example", optional_services=["home"])],
          domain_services_reviewed=["own.example", "shop.example", "blog.example"])
assert flag(two) is None
why = ds.gate_reason(two, ds.ACTION_IMAGE_BUILD)
assert "shop.example, blog.example" in why and "one domain" in why, why
assert ds.gate_reason(two, ds.ACTION_MESH_START) == ""
ok1 = cfg(domain_services_reviewed=["own.example", "shop.example", "blog.example"])
assert ds.gate_reason(ok1, ds.ACTION_IMAGE_BUILD) == ""
# the row says it, first
assert ds.describe("home").startswith(ds.HOME_ONE_DOMAIN_NOTE)
PY
then ok "G the Studio emits --home-domain and the service for one ticked domain, x86/rpi5 node images only; two are refused by name"
else bad "G the Studio's home emission or gate is wrong (see the traceback above)"
fi

echo "home-domain: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
