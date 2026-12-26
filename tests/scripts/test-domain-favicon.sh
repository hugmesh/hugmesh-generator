#!/usr/bin/env bash
# test-domain-favicon.sh — each domain's Studio tab icon reaches a new mesh
# (hugmesh-generator#1587; operator choice 2026-12-26: "every domain, once").
#
# What is pinned, by EXECUTING scripts/_domain-favicon-lib.sh over a scratch copy of
# specs/cluster/apps and the four builders that bake a cluster tree with --print-plan
# (no root, no network, no cluster):
#   A. no flag: the baked apps/31-admin-bff-api.yaml is byte-identical, and a client
#      image with no tree is a no-op;
#   B. every malformed value is refused with a --domain-favicon message: no '=', a bad
#      name, a URI that is not data:image/<png|x-icon|gif|webp>;base64, bad base64, an
#      empty or over-64-KiB icon, bytes of another type than the URI names, a repeated
#      domain, a missing value;
#   C. the render writes ONE patch, for the git-empty admin-bff-domain-favicon-seed
#      ConfigMap: binaryData first, then one key per domain whose value decodes to the
#      exact icon, in flag order; applying the ops yields that ConfigMap; nothing else
#      in 31 changes; it sits beside the domain-registry-import patch when both run;
#   D. refusals write nothing: icons past one ConfigMap's room, a missing 31, a 31 with
#      no `patches:` line to extend;
#   E. git: the seed ConfigMap ships with no keys and is a resource, and the Deployment
#      points app.domain-favicon.seed-dir at the optional volume it mounts;
#   F. the four builders take the flag (PLAN_DOMAIN_FAVICON in --print-plan, nothing
#      without it, a bad value refused), document it, and call the render after
#      rebrand_sysroot; the six builders with no cluster tree do not take it;
#   G. the Studio emits --domain-favicon for mesh node images of those four builders
#      only: the mesh's own domain first, then each row with an icon, each name once,
#      the stored value unchanged.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${REPO}/scripts/_domain-favicon-lib.sh"
IDP_LIB="${REPO}/scripts/_domain-idp-lib.sh"
ADMIN_REL="apps/31-admin-bff-api.yaml"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
F=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; F=$((F + 1)); }

# icon KIND SIZE -> a data: URI whose bytes start as KIND's file does, SIZE bytes long
icon() {
    python3 - "$1" "$2" <<'PY'
import base64, sys
kind, size = sys.argv[1], int(sys.argv[2])
head = {"png": bytes.fromhex("89504e470d0a1a0a0000000d49484452"),
        "x-icon": bytes.fromhex("000001000100"),
        "gif": b"GIF89a",
        "webp": b"RIFF\x10\x00\x00\x00WEBPVP8L"}[kind]
body = (head + bytes(range(256)) * (size // 256 + 1))[:size]
print(f"data:image/{kind};base64," + base64.b64encode(body).decode())
PY
}
PNG="$(icon png 300)"
GIF="$(icon gif 200)"
ICO="$(icon x-icon 120)"
WEBP="$(icon webp 90)"

# render NAME SPEC... -> rc; the tree is ${WORK}/NAME, output in ${WORK}/NAME.out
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
      for s in "$@"; do domain_favicon_add "${s}"; done
      domain_favicon_render "${WORK}/${name}" ) > "${WORK}/${name}.out" 2>&1
}
unchanged() { cmp -s "${REPO}/specs/cluster/${ADMIN_REL}" "${WORK}/$1/${ADMIN_REL}"; }

echo "== --domain-favicon: the build's tab icons (#1587) =="

# ── A ─────────────────────────────────────────────────────────────────────────────
render a0; rc=$?
{ [ "${rc}" -eq 0 ] && unchanged a0; } && ok "A no flag: the baked 31 is byte-identical" \
    || bad "A no flag changed 31 or failed (rc=${rc})"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_favicon_add "acme.example=${PNG}"
  domain_favicon_render "${WORK}/no-such-tree" ) >/dev/null 2>&1; rc=$?
{ [ "${rc}" -eq 0 ] && [ ! -e "${WORK}/no-such-tree" ]; } && ok "A a client image with no cluster tree: nothing written, no error" \
    || bad "A no-tree case: rc=${rc}"

# ── B ─────────────────────────────────────────────────────────────────────────────
refused() {  # refused LABEL SPEC... : the add must exit 1 with a --domain-favicon message
    local label="$1" out rc; shift
    out="$( ( err() { echo "ERR $*"; }; . "${LIB}"; for s in "$@"; do domain_favicon_add "${s}"; done; echo ACCEPTED ) 2>&1 )"; rc=$?
    if [ "${rc}" -ne 0 ] && [[ "${out}" == *"ERR --domain-favicon"* ]] && [[ "${out}" != *ACCEPTED* ]]; then
        ok "B refused: ${label}"
    else
        bad "B not refused: ${label} (rc=${rc}): ${out}"
    fi
}
BIG="$(icon png 65537)"
EDGE="$(icon png 65536)"
refused "no '='" "acme.example"
refused "a missing value" ""
refused "an uppercase name" "Acme.example=${PNG}"
refused "an empty name" "=${PNG}"
refused "a name with a slash" "a/b.example=${PNG}"
refused "a URI that is not data:" "acme.example=https://x.example/i.png"
refused "an SVG" "acme.example=data:image/svg+xml;base64,PHN2Zy8+"
refused "a URI with no ;base64," "acme.example=data:image/png,abcd"
refused "base64 of a bad length" "acme.example=data:image/png;base64,abc"
refused "base64 with a bad character" "acme.example=data:image/png;base64,ab-d"
refused "an icon over 64 KiB" "acme.example=${BIG}"
refused "a GIF labelled PNG" "acme.example=data:image/png;base64,${GIF#*;base64,}"
refused "text labelled PNG" "acme.example=data:image/png;base64,$(printf 'not an icon' | base64 | tr -d '\n=')="
refused "the same domain twice" "acme.example=${PNG}" "acme.example=${GIF}"
( err() { echo "ERR $*" >&2; exit 1; }; . "${LIB}"; domain_favicon_add "acme.example=${EDGE}"
  domain_favicon_add "b.example=${ICO}"; domain_favicon_add "c.example=${WEBP}" ) >/dev/null 2>&1 \
    && ok "B accepted: an icon of exactly 64 KiB, an ICO and a WebP" \
    || bad "B a valid icon was refused"

# ── C ─────────────────────────────────────────────────────────────────────────────
render c "acme.example=${PNG}" "shop.acme.example=${GIF}" "b.example=${ICO}"; rc=$?
if [ "${rc}" -eq 0 ] && [ -f "${WORK}/c/${ADMIN_REL}" ]; then
    python3 - "${WORK}/c/${ADMIN_REL}" "${REPO}/specs/cluster/manifests/admin-bff-api/domain-favicon-seed.yaml" \
        "acme.example=${PNG}" "shop.acme.example=${GIF}" "b.example=${ICO}" <<'PY' \
        && ok "C one patch fills the seed ConfigMap: one key per domain, the exact bytes, in flag order" \
        || bad "C the seed patch is wrong (see above)"
import base64, copy, sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
cm = yaml.safe_load(open(sys.argv[2]))
want = [(s.split("=", 1)[0], s.split(";base64,", 1)[1]) for s in sys.argv[3:]]
patches = app["spec"]["source"]["kustomize"]["patches"]
mine = [p for p in patches if p["target"].get("name") == "admin-bff-domain-favicon-seed"]
assert len(mine) == 1, mine
assert mine[0]["target"] == {"version": "v1", "kind": "ConfigMap", "name": "admin-bff-domain-favicon-seed"}, mine[0]["target"]
ops = yaml.safe_load(mine[0]["patch"])
assert ops[0] == {"op": "add", "path": "/binaryData", "value": {}}, ops[0]
assert [(o["op"], o["path"]) for o in ops[1:]] == [("add", "/binaryData/" + d) for d, _ in want], ops
# apply the JSON-6902 ops to the git ConfigMap, as kustomize does
out = copy.deepcopy(cm)
for o in ops:
    keys = o["path"].strip("/").split("/")
    tgt = out
    for k in keys[:-1]:
        tgt = tgt[k]
    tgt[keys[-1]] = o["value"]
assert list(out["binaryData"]) == [d for d, _ in want], out["binaryData"]
for d, b64 in want:
    assert out["binaryData"][d] == b64
    base64.b64decode(b64, validate=True)
assert "data" not in out, out
# the ops the other patches anchor on are still there
assert any(p["target"].get("name") == "idp-trust" for p in patches)
PY
    # the block is 5 lines (two comments, target, patch, the binaryData op) + one op per icon
    if diff <(cat "${REPO}/specs/cluster/${ADMIN_REL}") \
            <(awk '/^        # Written by the builder from --domain-favicon \(#1587\)/ {skip=8} skip>0 {skip--; next} {print}' "${WORK}/c/${ADMIN_REL}") >/dev/null; then
        ok "C only the inserted patch changed; the rest of 31 is byte-identical"
    else
        bad "C the render changed more of 31 than its one inserted patch"
    fi
    grep -q 'INFO Rendered 3 domain tab icon(s) into the admin-bff.s icon seed (acme.example,shop.acme.example,b.example)' "${WORK}/c.out" \
        && ok "C the build log names the domains" || bad "C no log line: $(cat "${WORK}/c.out")"
else
    bad "C the render failed (rc=${rc}): $(cat "${WORK}/c.out")"
fi
# with the domain import too: both patches, both parse
rm -rf "${WORK:?}/both"; mkdir -p "${WORK}/both"; cp -r "${REPO}/specs/cluster/apps" "${WORK}/both/apps"
( set -u; err() { echo "ERR $*" >&2; }; . "${IDP_LIB}"; . "${LIB}"
  domain_idp_add acme.example=own; domain_favicon_add "acme.example=${PNG}"
  domain_idp_render_appset "${WORK}/both" hugmesh
  domain_favicon_render "${WORK}/both" ) >/dev/null 2>&1; rc=$?
if [ "${rc}" -eq 0 ] && python3 - "${WORK}/both/${ADMIN_REL}" <<'PY'
import sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
names = [p["target"].get("name") for p in app["spec"]["source"]["kustomize"]["patches"]]
assert names.count("admin-bff-domain-registry-import") == 1, names
assert names.count("admin-bff-domain-favicon-seed") == 1, names
PY
then ok "C with --domain-idp too: the import and the seed patches sit side by side"
else bad "C the import and the seed do not combine (rc=${rc})"
fi

# ── D ─────────────────────────────────────────────────────────────────────────────
MANY=()
for i in $(seq 1 14); do MANY+=("d${i}.example=${EDGE}"); done
render d1 "${MANY[@]}"; rc=$?
{ [ "${rc}" -ne 0 ] && unchanged d1 && grep -q "ERR --domain-favicon: the 14 icons take" "${WORK}/d1.out"; } \
    && ok "D icons past one ConfigMap's room are refused and nothing is written" \
    || bad "D the size cap did not hold (rc=${rc}): $(tail -1 "${WORK}/d1.out")"
rm -rf "${WORK:?}/d2"; mkdir -p "${WORK}/d2/apps"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_favicon_add "acme.example=${PNG}"
  domain_favicon_render "${WORK}/d2" ) > "${WORK}/d2.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -q "has no apps/31-admin-bff-api.yaml" "${WORK}/d2.out"; } \
    && ok "D a baked tree with no 31 is refused" || bad "D a missing 31 was not refused (rc=${rc})"
rm -rf "${WORK:?}/d3"; mkdir -p "${WORK}/d3"; cp -r "${REPO}/specs/cluster/apps" "${WORK}/d3/apps"
sed -i 's/^      patches:$/      patchez:/' "${WORK}/d3/${ADMIN_REL}"; cp "${WORK}/d3/${ADMIN_REL}" "${WORK}/d3.before"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_favicon_add "acme.example=${PNG}"
  domain_favicon_render "${WORK}/d3" ) > "${WORK}/d3.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && cmp -s "${WORK}/d3.before" "${WORK}/d3/${ADMIN_REL}"; } \
    && ok "D a 31 with no patches: line is refused and left as it was" || bad "D the no-patches 31 was not refused (rc=${rc})"

# ── E ─────────────────────────────────────────────────────────────────────────────
python3 - "${REPO}/specs/cluster/manifests/admin-bff-api" <<'PY' \
    && ok "E git: the seed ConfigMap has no keys, is a resource, and the Deployment mounts it as the seed dir" \
    || bad "E the git side of the seed is wrong (see above)"
import os, sys, yaml
d = sys.argv[1]
cm = yaml.safe_load(open(os.path.join(d, "domain-favicon-seed.yaml")))
assert cm["kind"] == "ConfigMap" and cm["metadata"]["name"] == "admin-bff-domain-favicon-seed", cm
assert not cm.get("data") and not cm.get("binaryData"), cm
k = yaml.safe_load(open(os.path.join(d, "kustomization.yaml")))
assert "domain-favicon-seed.yaml" in k["resources"], k["resources"]
dep = yaml.safe_load(open(os.path.join(d, "deployment.yaml")))
spec = dep["spec"]["template"]["spec"]
c = [c for c in spec["containers"] if c["name"] == "hugmesh-admin-bff-api"][0]
env = {e["name"]: e for e in c["env"]}
path = env["APP_DOMAIN_FAVICON_SEED_DIR"]["value"]
mounts = {m["name"]: m for m in c["volumeMounts"]}
assert mounts["domain-favicon-seed"]["mountPath"] == path and mounts["domain-favicon-seed"]["readOnly"], mounts
vol = {v["name"]: v for v in spec["volumes"]}["domain-favicon-seed"]
assert vol["configMap"]["name"] == "admin-bff-domain-favicon-seed", vol
assert vol["configMap"]["optional"] is True, vol
assert "items" not in vol["configMap"], vol      # every key becomes a file named after it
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
    if [ "${RC}" -eq 0 ] && ! grep -q '^PLAN_DOMAIN_FAVICON=' "${WORK}/plan.txt"; then
        ok "F ${n}: no flag -> no PLAN_DOMAIN_FAVICON line"
    else
        bad "F ${n}: the no-flag plan failed or names icons (rc=${RC})"
    fi
    plan "${b}" "${X[@]}" --domain-favicon "a.example=${PNG}" --domain-favicon "b.example=${GIF}"
    if [ "${RC}" -eq 0 ] && grep -qx 'PLAN_DOMAIN_FAVICON=a.example,b.example' "${WORK}/plan.txt"; then
        ok "F ${n}: --domain-favicon is taken into the plan in order"
    else
        bad "F ${n}: --domain-favicon not in the plan (rc=${RC}): $(tail -1 "${WORK}/plan.txt")"
    fi
    plan "${b}" "${X[@]}" --domain-favicon "a.example=data:image/png;base64,${GIF#*;base64,}"
    { [ "${RC}" -ne 0 ] && grep -q -- '--domain-favicon a.example: the URI says image/png' "${WORK}/plan.txt"; } \
        && ok "F ${n}: a bad icon is refused before the build" || bad "F ${n}: a bad icon was not refused (rc=${RC})"
    grep -q -- '--domain-favicon D' "${REPO}/${b}" && ok "F ${n}: --help documents the flag" \
        || bad "F ${n}: no --domain-favicon in the usage text"
    python3 - "${REPO}/${b}" <<'PY' && ok "F ${n}: the render runs after rebrand_sysroot, beside the domain import" \
        || bad "F ${n}: the render call is missing or before rebrand_sysroot"
import re, sys
lines = [l.split("#", 1)[0] for l in open(sys.argv[1])]
def first(pat):
    return next(i for i, l in enumerate(lines) if re.search(pat, l))
re_brand = first(r"^\s*rebrand_sysroot\b")
idp = first(r"^\s*domain_idp_render_appset\b")
fav = first(r'^\s*domain_favicon_render "\$\{SYSROOT\}/var/lib/hugmesh/cluster"\s*$')
assert re_brand < idp < fav, (re_brand, idp, fav)
assert any(re.search(r'source "\$\{SCRIPT_DIR\}/scripts/_domain-favicon-lib.sh"', l) for l in lines)
PY
done
for b in "${REPO}"/build-*-stage4.sh; do
    b="$(basename "${b}")"
    case " ${TREE_BUILDERS} " in *" ${b} "*) continue ;; esac
    if grep -q -- '--domain-favicon)' "${REPO}/${b}"; then
        bad "F ${b}: a builder with no cluster tree parses --domain-favicon"
    else
        ok "F ${b}: no cluster tree, no --domain-favicon"
    fi
done

# ── G ─────────────────────────────────────────────────────────────────────────────
if PYTHONPATH="${REPO}/studio" python3 - <<'PY'
import base64
from hugmesh_studio.core.config import Domain, ImageConfig
png = "data:image/png;base64," + base64.b64encode(
    bytes.fromhex("89504e470d0a1a0a0000000d49484452000000200000002008060000007a7a7a7a")).decode()
gif = "data:image/gif;base64," + base64.b64encode(
    b"GIF89a\x10\x00\x10\x00\x00\x00\x00;").decode()
from hugmesh_studio.core import favicon
assert not favicon.problem(png), favicon.problem(png)
assert not favicon.problem(gif), favicon.problem(gif)
doms = [Domain(name="a.example", favicon=gif), Domain(name="b.example"),
        Domain(name="own.example", favicon=gif)]
def flags(**kw):
    a = ImageConfig(**kw)._domain_favicon_args()
    assert all(a[i] == "--domain-favicon" for i in range(0, len(a), 2)), a
    return [a[i + 1] for i in range(0, len(a), 2)]
want = [f"own.example={png}", f"a.example={gif}"]
base = dict(mode="mesh", role="backend", cluster_domain="own.example", cluster_favicon=png,
            domains=doms)
for plat in ("x86", "rpi5", "orangepi5", "orangepi4-lts"):
    assert flags(platform=plat, **base) == want, (plat, flags(platform=plat, **base))
assert flags(platform="x86", **{**base, "role": "laptop"}) == []           # client image
assert flags(platform="orangepi5", **{**base, "role": "orangepi5-desktop"}) == []
assert flags(platform="frite", **{**base, "role": "desktop"}) == []
assert flags(platform="x86", **{**base, "mode": "cloud"}) == []
assert flags(platform="x86", mode="mesh", role="backend", domains=[Domain(name="b.example")]) == []
# no own icon: the own domain's row icon is used, each name once
assert flags(platform="x86", **{**base, "cluster_favicon": ""}) == [f"a.example={gif}", f"own.example={gif}"]
args = ImageConfig(platform="x86", **base).to_cli_args()
i = args.index("--domain-favicon")
assert args[i + 1] == f"own.example={png}", args[i + 1]
PY
then ok "G the Studio emits --domain-favicon for mesh node images of the four builders only, own domain first"
else bad "G the Studio's --domain-favicon emission is wrong (see the traceback above)"
fi

echo "domain-favicon: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
