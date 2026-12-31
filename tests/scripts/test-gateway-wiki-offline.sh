#!/usr/bin/env bash
# test-gateway-wiki-offline.sh — the fe-gateway half of the offline wiki's read path
# (hugmesh-wiki-bff-api#40), in the one-pod shape of hugmesh-generator#1607.
#
# The gateway chart's `wikiOffline` adds exactly one route: Path=/wiki/offline/** to the reader
# pod (wiki-kiwix), ahead of every other route so the /wiki/** deep-link route never takes it,
# with PreserveHostHeader, because the pod picks the brand from the Host. Without it every
# request would arrive with the pod's own name as its Host and every domain's readers would get
# the default brand's pages.
#   A. off (the chart's default, the be/pki gateways): no wiki-offline route, and an explicit
#      false renders the same bytes.
#   B. the fe-gateway's own values (apps/20-gateway-fe.yaml) turn it on: the route comes first,
#      with its Path, server and filter, and every other route is unchanged.
#   C. a staged copy with PreserveHostHeader removed turns B red.
# A real `helm template`; FAILS (never skips) without helm or PyYAML.
# (The reader pod itself is tests/scripts/test-wiki-kiwix.sh.)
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
render() { local chart="$1"; shift; helm template hugmesh-fe-gateway "${chart}" "$@" 2>"${WORK}/render.err"; }
routes() {   # routes RENDERED -> JSON list of the routes, in order
    python3 - "$1" <<'PY'
import json, sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cm = [d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-routes")]
r = yaml.safe_load(cm[0]["data"]["application-routes.yml"])
print(json.dumps(r["spring"]["cloud"]["gateway"]["server"]["webflux"]["routes"]))
PY
}
check_b() {   # check_b OFF_ROUTES ON_ROUTES -> 0 when every B invariant holds
    python3 - "$1" "$2" <<'PY'
import json, sys
off = json.loads(open(sys.argv[1]).read()); on = json.loads(open(sys.argv[2]).read())
want = {"id": "wiki-offline", "uri": "http://wiki-kiwix.hugmesh-backend.svc.cluster.local:8080",
        "predicates": ["Path=/wiki/offline/**"], "filters": ["PreserveHostHeader"]}
sys.exit(0 if on[:1] == [want] and on[1:] == off else 1)
PY
}

echo "== A. off by default (be/pki) =="
render "${CHART}" > "${WORK}/a.yaml" || { bad "A helm template failed: $(head -c 300 "${WORK}/render.err")"; echo "== RESULT: ${P} passed, ${F} failed =="; exit 1; }
routes "${WORK}/a.yaml" > "${WORK}/a.json"
python3 -c 'import json,sys; sys.exit(0 if not [r for r in json.load(open(sys.argv[1])) if r["id"].startswith("wiki-offline")] else 1)' "${WORK}/a.json" \
    && ok "A no wiki-offline route by default" || bad "A a wiki-offline route renders by default"
render "${CHART}" --set wikiOffline=false > "${WORK}/a-false.yaml"
cmp -s "${WORK}/a.yaml" "${WORK}/a-false.yaml" \
    && ok "A an explicit wikiOffline=false renders the same bytes" || bad "A wikiOffline=false changed the render"

echo "== B. the fe-gateway turns it on =="
grep -qE '^wikiOffline: true$' "${WORK}/fe.yaml" && ok "B apps/20-gateway-fe.yaml sets wikiOffline: true" || bad "B the fe-gateway does not turn it on"
render "${CHART}" -f "${WORK}/fe.yaml" > "${WORK}/b.yaml" || bad "B helm template failed: $(head -c 300 "${WORK}/render.err")"
render "${CHART}" -f "${WORK}/fe.yaml" --set wikiOffline=false > "${WORK}/b-off.yaml"
routes "${WORK}/b.yaml" > "${WORK}/b.json"; routes "${WORK}/b-off.yaml" > "${WORK}/b-off.json"
check_b "${WORK}/b-off.json" "${WORK}/b.json" \
    && ok "B one route, first, to the reader pod with the Host kept; every other route unchanged" \
    || bad "B routes: $(head -c 600 "${WORK}/b.json")"

echo "== C. control: PreserveHostHeader removed in a staged copy turns B red =="
cp -r "${CHART}" "${WORK}/chart"
python3 - "${WORK}/chart/templates/configmap.yaml" <<'PY' || { bad "C anchor not found exactly once"; }
import sys
p = sys.argv[1]; s = open(p).read(); old = "                    - PreserveHostHeader\n"
if s.count(old) != 1: sys.exit(1)
open(p, "w").write(s.replace(old, ""))
PY
render "${WORK}/chart" -f "${WORK}/fe.yaml" > "${WORK}/c.yaml" && routes "${WORK}/c.yaml" > "${WORK}/c.json" \
    && { check_b "${WORK}/b-off.json" "${WORK}/c.json" && bad "C a route that drops the Host stayed green" || ok "C a route that drops the Host is caught"; } \
    || bad "C staged render failed: $(head -c 300 "${WORK}/render.err")"

echo
echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
