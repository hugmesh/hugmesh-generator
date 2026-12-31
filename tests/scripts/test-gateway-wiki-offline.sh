#!/usr/bin/env bash
# test-gateway-wiki-offline.sh — the fe-gateway half of the offline wiki's read path
# (hugmesh-wiki-bff-api#40, one kiwix-serve per brand).
#
# Each entry of the gateway chart's `wikiOfflineBrands` must add exactly one route:
# Host=<that brand's domain> and Path=/wiki/offline/** to that brand's own server
# (wiki-kiwix-<slug>), ahead of every other route so the /wiki/** deep-link route never
# takes it. A route without the Host predicate would send every domain's readers to one
# brand's pages. An empty list must change nothing.
#   A. as shipped: no wiki-offline route, and an explicitly empty list renders the same
#      bytes as an absent one.
#   B. two brands, set the way ArgoCD passes helm parameters: the two routes come first,
#      each with its own Host, Path and server, and every other route is unchanged.
#   C. a staged copy with the Host predicate removed turns B red.
# A real `helm template`; FAILS (never skips) without helm or PyYAML.
# (The per-brand servers themselves are tests/scripts/test-wiki-kiwix.sh.)
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHART="${REPO}/specs/cluster/charts/hugmesh-gateway"
FE_APP="${REPO}/specs/cluster/apps/20-gateway-fe.yaml"
for b in helm python3; do
    command -v "${b}" >/dev/null 2>&1 || { echo "FAIL ${b} is required (an absent tool is a FAIL here, never a skip)"; exit 1; }
done
python3 -c 'import yaml' 2>/dev/null || { echo "FAIL python3 yaml (PyYAML) is required"; exit 1; }

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/gateway-wiki-offline.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

python3 - "${FE_APP}" > "${WORK}/fe.yaml" <<'PY' || { echo "FAIL cannot read ${FE_APP}"; exit 1; }
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "Application"]
sys.stdout.write(docs[0]["spec"]["source"]["helm"]["values"])
PY
render() { local chart="$1"; shift; helm template hugmesh-fe-gateway "${chart}" -f "${WORK}/fe.yaml" "$@" 2>"${WORK}/render.err"; }
routes() {   # routes RENDERED -> JSON list of the routes, in order
    python3 - "$1" <<'PY'
import json, sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cm = [d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-routes")]
r = yaml.safe_load(cm[0]["data"]["application-routes.yml"])
print(json.dumps(r["spring"]["cloud"]["gateway"]["server"]["webflux"]["routes"]))
PY
}
SETS=(--set "wikiOfflineBrands[0].slug=alpha" --set "wikiOfflineBrands[0].domain=alpha.example"
      --set "wikiOfflineBrands[1].slug=beta"  --set "wikiOfflineBrands[1].domain=beta.example")

check_b() {   # check_b A_ROUTES B_ROUTES -> 0 when every B invariant holds
    python3 - "$1" "$2" <<'PY'
import json, sys
a = json.loads(open(sys.argv[1]).read()); b = json.loads(open(sys.argv[2]).read())
want = [{"id": "wiki-offline-%s" % s,
         "uri": "http://wiki-kiwix-%s.hugmesh-backend.svc.cluster.local:8080" % s,
         "predicates": ["Host=%s.example" % s, "Path=/wiki/offline/**"]} for s in ("alpha", "beta")]
sys.exit(0 if b[:2] == want and b[2:] == a else 1)
PY
}

echo "== A. as shipped: no offline wiki route =="
render "${CHART}" > "${WORK}/a.yaml" || { bad "A helm template failed: $(head -c 300 "${WORK}/render.err")"; echo "== RESULT: ${P} passed, ${F} failed =="; exit 1; }
routes "${WORK}/a.yaml" > "${WORK}/a.json"
python3 -c 'import json,sys; sys.exit(0 if not [r for r in json.load(open(sys.argv[1])) if r["id"].startswith("wiki-offline")] else 1)' "${WORK}/a.json" \
    && ok "A no wiki-offline route without an entry" || bad "A a wiki-offline route renders with no entry"
render "${CHART}" --set-json 'wikiOfflineBrands=[]' > "${WORK}/a-empty.yaml"
cmp -s "${WORK}/a.yaml" "${WORK}/a-empty.yaml" \
    && ok "A an explicitly empty wikiOfflineBrands renders the same bytes as an absent one" \
    || bad "A an empty wikiOfflineBrands changed the render"

echo "== B. two brands =="
render "${CHART}" "${SETS[@]}" > "${WORK}/b.yaml" || bad "B helm template failed: $(head -c 300 "${WORK}/render.err")"
routes "${WORK}/b.yaml" > "${WORK}/b.json"
check_b "${WORK}/a.json" "${WORK}/b.json" \
    && ok "B one route per brand, first, each with its own Host, Path and server; every other route unchanged" \
    || bad "B routes: $(head -c 600 "${WORK}/b.json")"

echo "== C. control: the Host predicate removed in a staged copy turns B red =="
cp -r "${CHART}" "${WORK}/chart"
python3 - "${WORK}/chart/templates/configmap.yaml" <<'PY' || { bad "C anchor not found exactly once"; }
import sys
p = sys.argv[1]; s = open(p).read(); old = "                    - Host={{ .domain }}\n"
if s.count(old) != 1: sys.exit(1)
open(p, "w").write(s.replace(old, ""))
PY
render "${WORK}/chart" "${SETS[@]}" > "${WORK}/c.yaml" && routes "${WORK}/c.yaml" > "${WORK}/c.json" \
    && { check_b "${WORK}/a.json" "${WORK}/c.json" && bad "C a route with no Host predicate stayed green" || ok "C a route with no Host predicate is caught"; } \
    || bad "C staged render failed: $(head -c 300 "${WORK}/render.err")"

echo
echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
