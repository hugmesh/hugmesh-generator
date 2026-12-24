#!/usr/bin/env bash
# test-domain-idp-appset.sh — the build-time writer of the casdoor-domains
# ApplicationSet elements (hugmesh-generator#266; operator choice 2026-12-22: the
# --domain-idp build flag is the input channel).
#
# What is pinned, by EXECUTING scripts/_domain-idp-lib.sh's domain_idp_render_appset
# over a scratch copy of specs/cluster (no root, no network, no cluster):
#   A. no own domain: the baked 05b is byte-identical (an image built without the
#      flag keeps its bytes), and a client image with no tree is a no-op;
#   B. own domains become elements in flag order, superdomain ones do not: slug from
#      the Studio's default_brand_id rule or `own:<id>`, casdoorOrg = nsPrefix = slug
#      (decision 29a), every field the template dereferences under missingkey=error;
#   C. the SELinux pairs follow admin-bff McsCategoryAllocator (decision 29c): slot n
#      = (s0:c<256+2n>, s0:c<257+2n>), all distinct, above every category the static
#      platform manifests use;
#   D. only the elements line changes: the rest of the file is byte-identical;
#   E. refusals write nothing: two domains with one id, an id the platform's own
#      namespaces use (hugmesh, and the brand), an over-long id, a missing 05b, a 05b
#      with no `elements: []` to fill;
#   F. the git copy still ships `elements: []`, and the four builders that bake a
#      cluster tree call the writer after apply_idp_external;
#   G. the Studio emits --domain-idp for own-Casdoor rows of mesh node images only;
#   H. the same rows reach the admin-bff's first-start import (decision 2026-12-23, 1A):
#      one op in the baked apps/31-admin-bff-api.yaml fills the git-empty
#      admin-bff-domain-registry-import ConfigMap with the importer's contract
#      (DomainRegistryFirstStartImporter) and the same SELinux pairs as 05b, the
#      Deployment reads the path from that ConfigMap and mounts its domains.json, and
#      the render refuses a baked tree with no 31 or no patches list to extend.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${REPO}/scripts/_domain-idp-lib.sh"
APPSET_REL="apps/05b-casdoor-domains.yaml"
ADMIN_REL="apps/31-admin-bff-api.yaml"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
F=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; F=$((F + 1)); }

# render NAME BRAND SPEC... -> rc; the tree is ${WORK}/NAME, output in ${WORK}/NAME.out
render() {
    local name="$1" brand="$2"; shift 2
    rm -rf "${WORK:?}/${name}"
    mkdir -p "${WORK}/${name}"
    cp -r "${REPO}/specs/cluster/apps" "${WORK}/${name}/apps"
    ( set -u
      err()  { echo "ERR $*" >&2; }
      info() { echo "INFO $*"; }
      # shellcheck disable=SC1090
      . "${LIB}"
      for s in "$@"; do domain_idp_add "${s}"; done
      domain_idp_render_appset "${WORK}/${name}" "${brand}" ) > "${WORK}/${name}.out" 2>&1
}
elements() {  # elements NAME -> the rendered element list as JSON
    python3 - "${WORK}/$1/${APPSET_REL}" <<'PY'
import json, sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
print(json.dumps(d["spec"]["generators"][0]["list"]["elements"]))
PY
}
unchanged() {  # both files the render writes are byte-identical to git
    cmp -s "${REPO}/specs/cluster/${APPSET_REL}" "${WORK}/$1/${APPSET_REL}" \
        && cmp -s "${REPO}/specs/cluster/${ADMIN_REL}" "${WORK}/$1/${ADMIN_REL}"
}

echo "== domain_idp_render_appset (#266) =="

# ── A ─────────────────────────────────────────────────────────────────────────────
render a0 hugmesh; rc=$?
{ [ "${rc}" -eq 0 ] && unchanged a0; } && ok "A no flag: the baked 05b and 31 are byte-identical" \
    || bad "A no flag changed the file or failed (rc=${rc})"
render a1 hugmesh acme.example=superdomain; rc=$?
{ [ "${rc}" -eq 0 ] && unchanged a1; } && ok "A only =superdomain: the baked 05b and 31 are byte-identical" \
    || bad "A =superdomain changed the file or failed (rc=${rc})"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_idp_add acme.example=own
  domain_idp_render_appset "${WORK}/no-such-tree" hugmesh ) >/dev/null 2>&1; rc=$?
[ "${rc}" -eq 0 ] && [ ! -e "${WORK}/no-such-tree" ] && ok "A a client image with no cluster tree: nothing written, no error" \
    || bad "A no-tree case: rc=${rc}"

# ── B / C / D ─────────────────────────────────────────────────────────────────────
render b hugmesh acme.example=own b.example=superdomain shop.acme.example=own:shop example.org.test=own; rc=$?
if [ "${rc}" -ne 0 ]; then
    bad "B a valid set failed to render (rc=${rc}): $(cat "${WORK}/b.out")"
else
    j="$(elements b)"
    python3 - "${j}" "${REPO}/specs/cluster/${APPSET_REL}" <<'PY' && ok "B elements: own domains only, in flag order, slug/org/nsPrefix as decided, every template field present" || bad "B the elements are wrong: ${j}"
import json, re, sys
els = json.loads(sys.argv[1])
want = [("acme-example", "acme.example"), ("shop", "shop.acme.example"),
        ("example-org-test", "example.org.test")]
assert [(e["slug"], e["clusterDomain"]) for e in els] == want, els
for e in els:
    assert e["casdoorOrg"] == e["slug"] == e["nsPrefix"], e
    assert e["idp"] == "own", e
src = open(sys.argv[2]).read()
fields = set(re.findall(r"\{\{\s*\.(\w+)\s*\}\}", src))
missing = [(e["slug"], f) for e in els for f in fields if f not in e]
assert not missing, missing
PY
    python3 - "${j}" "${REPO}/specs/cluster" <<'PY' && ok "C SELinux pairs: admin-bff's slots (c256+2n, c257+2n), distinct, above every static category" || bad "C the SELinux pairs are wrong: ${j}"
import json, os, re, sys
els = json.loads(sys.argv[1])
got = [(e["selinuxLevel"], e["selinuxLevelPg"]) for e in els]
want = [(f"s0:c{256 + 2 * n}", f"s0:c{257 + 2 * n}") for n in range(len(els))]
assert got == want, got
flat = [c for p in got for c in p]
assert len(set(flat)) == len(flat), flat
static = set()
for root, _d, files in os.walk(sys.argv[2]):
    for f in files:
        if f.endswith((".yaml", ".yml")):
            static |= {int(m) for m in re.findall(r"s0:c(\d+)\b", open(os.path.join(root, f), errors="replace").read())}
assert static and max(static) < 256, sorted(static)[-5:]
PY
    if diff <(grep -vE '^[[:space:]]+elements: \[\]$' "${REPO}/specs/cluster/${APPSET_REL}") \
            <(python3 - "${WORK}/b/${APPSET_REL}" <<'PY'
import sys
out, skip = [], False
for line in open(sys.argv[1]):
    if line.rstrip("\n") == "        elements:":
        skip = True
        continue
    if skip and line.startswith("          "):
        continue
    skip = False
    out.append(line)
sys.stdout.write("".join(out))
PY
            ) >/dev/null; then
        ok "D only the elements line changed; the rest of 05b is byte-identical"
    else
        bad "D the render changed more of 05b than its elements line"
    fi
fi

# ── E ─────────────────────────────────────────────────────────────────────────────
refused() {  # refused TAG EXPECT BRAND SPEC...
    local tag="$1" expect="$2" brand="$3"; shift 3
    render "${tag}" "${brand}" "$@"; local rc=$?
    if [ "${rc}" -ne 0 ] && grep -qF -- "${expect}" "${WORK}/${tag}.out" && unchanged "${tag}"; then
        ok "E refused, nothing written: ${tag}"
    else
        bad "E ${tag} not refused as expected (rc=${rc}): $(tr '\n' ' ' < "${WORK}/${tag}.out")"
    fi
}
refused shared-id "share the id 'acme-example'" hugmesh acme.example=own acme-example=own
refused shared-explicit-id "share the id 'x'" hugmesh a.example=own:x b.example=own:x
refused platform-ns "hugmesh-pki namespace" hugmesh hugmesh=own
refused brand-ns "acme-pki namespace" acme acme.example=own:acme
render long hugmesh "$(printf 'a%.0s' $(seq 1 60)).example=own"; rc=$?
{ [ "${rc}" -ne 0 ] && grep -qF "at most 59 characters" "${WORK}/long.out" && unchanged long; } \
    && ok "E refused, nothing written: an id too long for <id>-pki" \
    || bad "E the over-long id was not refused (rc=${rc}): $(cat "${WORK}/long.out")"
render no-appset hugmesh
rm -f "${WORK}/no-appset/${APPSET_REL}"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_idp_add acme.example=own
  domain_idp_render_appset "${WORK}/no-appset" hugmesh ) > "${WORK}/no-appset.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -qF "has no apps/05b-casdoor-domains.yaml" "${WORK}/no-appset.out"; } \
    && ok "E refused: own domains but the baked tree has no 05b" || bad "E missing 05b not refused (rc=${rc})"
render filled hugmesh
sed -i -E 's/^([[:space:]]+)elements: \[\]$/\1elements:/' "${WORK}/filled/${APPSET_REL}"
cp "${WORK}/filled/${APPSET_REL}" "${WORK}/filled.before"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_idp_add acme.example=own
  domain_idp_render_appset "${WORK}/filled" hugmesh ) > "${WORK}/filled.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -qF "exactly one 'elements: []'" "${WORK}/filled.out" \
  && cmp -s "${WORK}/filled.before" "${WORK}/filled/${APPSET_REL}"; } \
    && ok "E refused, nothing written: a 05b with no 'elements: []' to fill" \
    || bad "E a 05b without the empty list was not refused (rc=${rc})"
( err() { echo "ERR $*" >&2; exit 1; }; . "${LIB}"; domain_idp_add "a.example=own:Bad_Id" ) >/dev/null 2>&1 \
    && bad "E parse: own:<id> with an invalid id was accepted" \
    || ok "E parse: own:<id> with an invalid id is refused"

# ── F ─────────────────────────────────────────────────────────────────────────────
[ "$(grep -cE '^[[:space:]]+elements: \[\]$' "${REPO}/specs/cluster/${APPSET_REL}")" = 1 ] \
    && ok "F the git copy of 05b still ships 'elements: []' (a committed row would deploy on every cluster)" \
    || bad "F the git copy of 05b no longer ships exactly one empty element list"
for b in build-x86-host-stage4.sh build-rpi5-stage4.sh build-orangepi5-stage4.sh build-orangepi4-lts-stage4.sh; do
    code="$(sed -E 's/[[:space:]]#.*$//; /^[[:space:]]*#/d' "${REPO}/${b}")"
    idp_ln="$(grep -nE '^[[:space:]]*apply_idp_external[[:space:]]*$' <<<"${code}" | tail -1 | cut -d: -f1)"
    r_ln="$(grep -nE '^[[:space:]]*domain_idp_render_appset "\$\{SYSROOT\}/var/lib/hugmesh/cluster" "\$\{BRAND\}"' <<<"${code}" | head -1 | cut -d: -f1)"
    if [ -n "${idp_ln}" ] && [ -n "${r_ln}" ] && [ "${r_ln}" -gt "${idp_ln}" ]; then
        ok "F ${b}: renders the elements after apply_idp_external (line ${r_ln} > ${idp_ln})"
    else
        bad "F ${b}: no domain_idp_render_appset after apply_idp_external (apply=${idp_ln:-none} render=${r_ln:-none})"
    fi
done

# ── G ─────────────────────────────────────────────────────────────────────────────
if PYTHONPATH="${REPO}/studio" python3 - <<'PY'
from hugmesh_studio.core.config import Domain, ImageConfig, DOMAIN_IDP_OWN
doms = [Domain(name="acme.example", idp=DOMAIN_IDP_OWN),
        Domain(name="b.example"),
        Domain(name="shop.acme.example", id="shop", idp=DOMAIN_IDP_OWN)]
def flags(**kw):
    a = ImageConfig(**kw)._domain_idp_args()
    return [a[i + 1] for i in range(0, len(a), 2)]
want = ["acme.example=own", "shop.acme.example=own:shop"]
assert flags(mode="mesh", platform="x86", role="backend", domains=doms) == want
assert flags(mode="mesh", platform="rpi5", role="backend", domains=doms) == want
assert flags(mode="mesh", platform="orangepi5", role="backend", domains=doms) == want
assert flags(mode="mesh", platform="x86", role="laptop", domains=doms) == []      # client image
assert flags(mode="mesh", platform="orangepi5", role="orangepi5-desktop", domains=doms) == []
assert flags(mode="mesh", platform="frite", role="desktop", domains=doms) == []
assert flags(mode="mesh", platform="x86", role="backend", domains=[Domain(name="b.example")]) == []
assert flags(mode="mesh", platform="x86", role="backend", cluster_domain="acme.example",
             domains=doms) == ["shop.acme.example=own:shop"]                       # the mesh's own domain
cfg = ImageConfig(mode="mesh", platform="x86", role="backend", domains=doms)
args = cfg.to_cli_args()
assert "--domain-idp" in args and args[args.index("--domain-idp") + 1] == "acme.example=own", args
PY
then ok "G the Studio emits --domain-idp for own-Casdoor rows of mesh node images only, in table order"
else bad "G the Studio's --domain-idp emission is wrong (see the traceback above)"
fi

# ── H ─────────────────────────────────────────────────────────────────────────────
if [ -f "${WORK}/b/${ADMIN_REL}" ]; then
    python3 - "${WORK}/b/${ADMIN_REL}" "$(elements b)" <<'PY' && ok "H the baked 31 fills the import ConfigMap: importer contract, the 05b rows and pairs, the mounted path" || bad "H the admin-bff import op is wrong (see above)"
import json, re, sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
els = json.loads(sys.argv[2])
patches = app["spec"]["source"]["kustomize"]["patches"]
mine = [p for p in patches if p["target"].get("name") == "admin-bff-domain-registry-import"]
assert len(mine) == 1, mine
assert mine[0]["target"] == {"version": "v1", "kind": "ConfigMap", "name": "admin-bff-domain-registry-import"}, mine[0]["target"]
ops = {o["path"]: o for o in yaml.safe_load(mine[0]["patch"])}
assert set(ops) == {"/data/import-path", "/data/domains.json"}, ops
assert all(o["op"] == "replace" for o in ops.values()), ops
assert ops["/data/import-path"]["value"] == "/etc/hugmesh/domain-registry/domains.json", ops
rows = json.loads(ops["/data/domains.json"]["value"])
assert len(rows) == len(els), (rows, els)
dns = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$")
for r, e in zip(rows, els):
    for k in ("clusterDomain", "nsPrefix", "casdoorOrg", "idp", "selinuxLevel", "selinuxLevelPg"):
        assert r[k] == e[k], (k, r, e)
    assert dns.match(r["clusterDomain"]) and len(r["clusterDomain"]) <= 253, r
    assert re.match(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", r["nsPrefix"]) and len(r["nsPrefix"]) <= 59, r
    lo = int(r["selinuxLevel"].split(":c")[1]); hi = int(r["selinuxLevelPg"].split(":c")[1])
    assert lo % 2 == 0 and 256 <= lo <= 1022 and hi == lo + 1, r
# the idp-trust ops rewrite_idp_sysroot anchors on are still there, untouched
assert any(p["target"].get("name") == "idp-trust" for p in patches)
PY
    if diff <(cat "${REPO}/specs/cluster/${ADMIN_REL}") \
            <(awk '/^        # Written by the builder from --domain-idp \(#266\): the own-Casdoor domains, for$/ {skip=6} skip>0 {skip--; next} {print}' "${WORK}/b/${ADMIN_REL}") >/dev/null; then
        ok "H only the inserted patch changed; the rest of 31 is byte-identical"
    else
        bad "H the render changed more of 31 than its one inserted patch"
    fi
else
    bad "H the render left no baked 31"
fi
python3 - "${REPO}/specs/cluster/manifests/admin-bff-api" "${LIB}" <<'PY' && ok "H git: the import ConfigMap ships empty, is a resource, and the Deployment reads its path and mounts its file" || bad "H the git side of the admin-bff import is wrong (see above)"
import os, re, sys, yaml
d = sys.argv[1]
cm = yaml.safe_load(open(os.path.join(d, "domain-registry-import.yaml")))
assert cm["kind"] == "ConfigMap" and cm["metadata"]["name"] == "admin-bff-domain-registry-import", cm
assert cm["data"] == {"import-path": "", "domains.json": "[]"}, cm["data"]
k = yaml.safe_load(open(os.path.join(d, "kustomization.yaml")))
assert "domain-registry-import.yaml" in k["resources"], k["resources"]
dep = yaml.safe_load(open(os.path.join(d, "deployment.yaml")))
spec = dep["spec"]["template"]["spec"]
c = [x for x in spec["containers"] if x["name"] == "hugmesh-admin-bff-api"][0]
env = [e for e in c["env"] if e["name"] == "APP_DOMAIN_REGISTRY_IMPORT_PATH"]
assert len(env) == 1, env
ref = env[0]["valueFrom"]["configMapKeyRef"]
assert ref == {"name": "admin-bff-domain-registry-import", "key": "import-path", "optional": True}, ref
vol = [v for v in spec["volumes"] if v["name"] == "domain-registry-import"][0]
assert vol["configMap"] == {"name": "admin-bff-domain-registry-import", "optional": True,
                            "items": [{"key": "domains.json", "path": "domains.json"}]}, vol
mnt = [m for m in c["volumeMounts"] if m["name"] == "domain-registry-import"][0]
assert mnt.get("readOnly") is True, mnt
want = re.search(r'^DOMAIN_IDP_IMPORT_FILE="([^"]+)"$', open(sys.argv[2]).read(), re.M).group(1)
assert os.path.join(mnt["mountPath"], "domains.json") == want, (mnt, want)
PY
render no-admin hugmesh
rm -f "${WORK}/no-admin/${ADMIN_REL}"
cp "${WORK}/no-admin/${APPSET_REL}" "${WORK}/no-admin.before"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_idp_add acme.example=own
  domain_idp_render_appset "${WORK}/no-admin" hugmesh ) > "${WORK}/no-admin.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -qF "has no apps/31-admin-bff-api.yaml" "${WORK}/no-admin.out" \
  && cmp -s "${WORK}/no-admin.before" "${WORK}/no-admin/${APPSET_REL}"; } \
    && ok "H refused, 05b untouched: own domains but the baked tree has no 31" \
    || bad "H a missing 31 was not refused cleanly (rc=${rc})"
render no-patches hugmesh
sed -i 's/^      patches:$/      patchez:/' "${WORK}/no-patches/${ADMIN_REL}"
cp "${WORK}/no-patches/${APPSET_REL}" "${WORK}/no-patches.before"
( err() { echo "ERR $*" >&2; }; . "${LIB}"; domain_idp_add acme.example=own
  domain_idp_render_appset "${WORK}/no-patches" hugmesh ) > "${WORK}/no-patches.out" 2>&1; rc=$?
{ [ "${rc}" -ne 0 ] && grep -qF "exactly one '      patches:'" "${WORK}/no-patches.out" \
  && cmp -s "${WORK}/no-patches.before" "${WORK}/no-patches/${APPSET_REL}"; } \
    && ok "H refused, 05b untouched: a 31 with no patches list to extend" \
    || bad "H a 31 without its patches list was not refused cleanly (rc=${rc})"

printf '\n== domain-idp appset: %d passed, %d failed ==\n' "${P}" "${F}"
[ "${F}" -eq 0 ]
