#!/usr/bin/env bash
# test-lan-dns-zone.sh — the lan-dns zone follows the mesh's domain (issue #530,
# audit item 7).
#
# ArgoCD serves manifests/lan-dns from GIT; only apps/09-lan-dns.yaml comes from the
# image's baked tree. rebrand_sysroot()'s domain sed over the baked manifests/ copy
# therefore never reached the Corefile, and a custom-domain mesh's LAN resolver kept
# answering for hugmesh.net. Now the Corefile's zone is CoreDNS's {$LAN_DNS_ZONE},
# the Deployment sets LAN_DNS_ZONE from a local-config carrier, and the baked
# Application's one-line op sets the carrier, which rebrand_sysroot does rewrite.
#
#   A. static: the Corefile zone is {$LAN_DNS_ZONE}, nothing else names a zone, the
#      Deployment carries the env, the carrier and the op exist;
#   B. END TO END for both builders that walk the baked cluster tree: run the
#      builder's own rebrand_sysroot over a copy of apps/, render the BAKED
#      Application against the GIT directory through real kustomize (what ArgoCD
#      does), and read LAN_DNS_ZONE back: the custom domain on a custom-domain
#      build, hugmesh.net by default; the carrier is never emitted; no sentinel
#      leaks;
#   C. negative control: the same render with the op removed keeps hugmesh.net.
#
# Needs kustomize or kubectl, and PyYAML (tests/scripts/lib/idp_issuer_render.py).
# Exits 2 rather than reporting a pass without them. Exit 0 = all pass.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RENDER="${REPO}/tests/scripts/lib/idp_issuer_render.py"
APP="specs/cluster/apps/09-lan-dns.yaml"
DIR="specs/cluster/manifests/lan-dns"
KEY="Deployment/lan-dns/coredns/LAN_DNS_ZONE"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

command -v kustomize >/dev/null 2>&1 || command -v kubectl >/dev/null 2>&1 || {
  echo "FATAL: neither kustomize nor kubectl on PATH -- this suite renders what ArgoCD renders; refusing to report a pass"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "FATAL: PyYAML missing"; exit 2; }

TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/lan-dns-zone.XXXXXX")" || exit 2
trap 'rm -rf "${TMPROOT}"' EXIT
# the builders' logging helpers, which rebrand_sysroot calls
banner() { :; }; info() { :; }; warn() { :; }
extract_fn() { awk "/^$1\\(\\) \\{/{p=1} p{print} /^\\}/{if(p){exit}}" "$2"; }
# python reads every JSON field from a FILE, never a pipe into a quiet grep
field() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));v=d
for k in sys.argv[2:]: v=(v or {}).get(k)
print(json.dumps(v))' "$@"; }

echo "== (A) the zone is an environment value, set from the baked Application =="
CF="${REPO}/${DIR}/configmap.yaml"
grep -v '^[[:space:]]*#' "${CF}" > "${TMPROOT}/cf.txt"
if grep -qE '^[[:space:]]+\{\$LAN_DNS_ZONE\} \{$' "${TMPROOT}/cf.txt"; then
  ok "the Corefile's zone block is {\$LAN_DNS_ZONE}"
else
  bad "the Corefile has no '{\$LAN_DNS_ZONE} {' zone block"
fi
if grep -qE '^[[:space:]]+[a-z0-9.-]+\.[a-z]+ \{$' "${TMPROOT}/cf.txt"; then
  bad "the Corefile still names a literal zone: $(grep -m1 -E '^[[:space:]]+[a-z0-9.-]+\.[a-z]+ \{$' "${TMPROOT}/cf.txt")"
else
  ok "the Corefile names no literal zone"
fi
grep -q 'name: LAN_DNS_ZONE' "${REPO}/${DIR}/deployment.yaml" \
  && ok "the Deployment sets LAN_DNS_ZONE" || bad "the Deployment does not set LAN_DNS_ZONE"
grep -q 'platform.hugmesh.net/lan-dns-zone: "hugmesh.net"' "${REPO}/${DIR}/kustomization.yaml" \
  && ok "the git kustomization carries the lan-dns-zone value surface" \
  || bad "the git kustomization has no lan-dns-zone carrier"
grep -qF '{ op: replace, path: /metadata/annotations/platform.hugmesh.net~1lan-dns-zone, value: "hugmesh.net" }' "${REPO}/${APP}" \
  && ok "apps/09 carries the one-line op (sed-anchorable)" \
  || bad "apps/09 has no one-line lan-dns-zone op"

echo "== (B) the builder's rebrand, then what ArgoCD renders =="
render() {  # <baked app> <out json>
  python3 "${RENDER}" env "$1" "${REPO}/${DIR}" > "$2" 2>"$2.err" || true
  [ -s "$2" ] || echo '{"error": "no output"}' > "$2"
}
count() {  # <baked app> <out json>
  python3 "${RENDER}" count "$1" "${REPO}/${DIR}" "platform.hugmesh.net/lan-dns-zone" "local-config" > "$2" 2>/dev/null || true
  [ -s "$2" ] || echo '{"error": "no output"}' > "$2"
}

render "${REPO}/${APP}" "${TMPROOT}/default.json"
if [ "$(field "${TMPROOT}/default.json" error)" = "null" ] \
   && [ "$(field "${TMPROOT}/default.json" env "${KEY}")" = '"hugmesh.net"' ]; then
  ok "the shipped Application renders LAN_DNS_ZONE=hugmesh.net"
else
  bad "the shipped render: error=$(field "${TMPROOT}/default.json" error) zone=$(field "${TMPROOT}/default.json" env "${KEY}")"
fi
count "${REPO}/${APP}" "${TMPROOT}/count.json"
if [ "$(field "${TMPROOT}/count.json" counts "platform.hugmesh.net/lan-dns-zone")" = "0" ] \
   && [ "$(field "${TMPROOT}/count.json" counts local-config)" = "0" ]; then
  ok "the carrier ConfigMap is never emitted"
else
  bad "the render emits the carrier: $(cat "${TMPROOT}/count.json")"
fi

for b in build-x86-host-stage4.sh build-rpi5-stage4.sh; do
  for fn in _sed_rep_escape rebrand_sysroot; do
    s="$(extract_fn "${fn}" "${REPO}/${b}")"
    [ -n "${s}" ] || { bad "${b}: could not extract ${fn}"; continue 2; }
    eval "${s}"
  done
  for corner in "hugmesh hugmesh example.org" "acme widgetco mesh.acme.test"; do
    read -r brand org domain <<<"${corner}"
    SYSROOT="${TMPROOT}/sr"; rm -rf "${SYSROOT}"
    mkdir -p "${SYSROOT}/var/lib/hugmesh/cluster" "${SYSROOT}/etc/hugmesh"
    cp -r "${REPO}/specs/cluster/apps" "${SYSROOT}/var/lib/hugmesh/cluster/apps"
    BRAND="${brand}" ORG="${org}" BRAND_TITLE="Acme Mesh" CLUSTER_DOMAIN="${domain}" \
      GAMES_DOMAIN=acme.games rebrand_sysroot >/dev/null 2>&1
    baked="${SYSROOT}/var/lib/hugmesh/cluster/apps/09-lan-dns.yaml"
    tag="${b} BRAND=${brand} DOMAIN=${domain}"
    render "${baked}" "${TMPROOT}/r.json"
    if [ "$(field "${TMPROOT}/r.json" error)" != "null" ]; then
      bad "${tag}: kustomize errored: $(field "${TMPROOT}/r.json" error)"; continue
    fi
    [ "$(field "${TMPROOT}/r.json" env "${KEY}")" = "\"${domain}\"" ] \
      && ok "${tag}: lan-dns answers for ${domain}" \
      || bad "${tag}: LAN_DNS_ZONE is $(field "${TMPROOT}/r.json" env "${KEY}"), expected ${domain}"
    [ "$(field "${TMPROOT}/r.json" sentinel_leak)" = "false" ] \
      && ok "${tag}: no sentinel leak" || bad "${tag}: a @@SDSYS...@@ sentinel reached the render"
    # (C) negative control: without the op the git default stands
    python3 - "${baked}" "${TMPROOT}/noop.yaml" <<'PY'
import sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
app["spec"]["source"].pop("kustomize", None)
yaml.safe_dump(app, open(sys.argv[2], "w"), sort_keys=False)
PY
    render "${TMPROOT}/noop.yaml" "${TMPROOT}/n.json"
    [ "$(field "${TMPROOT}/n.json" env "${KEY}")" = '"hugmesh.net"' ] \
      && ok "${tag}: control -- with the op removed the zone stays hugmesh.net" \
      || bad "${tag}: control did not bite (zone $(field "${TMPROOT}/n.json" env "${KEY}"))"
  done
done

echo
echo "== ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
