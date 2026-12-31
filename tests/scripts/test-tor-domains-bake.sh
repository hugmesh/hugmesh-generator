#!/usr/bin/env bash
# test-tor-domains-bake.sh — a domain ticked for its own Tor front door gets an onion
# on a built node (hugmesh-generator#582, the node-image half; decision 68 = A).
#
# What is pinned, by EXECUTING scripts/_tor-domains-lib.sh, the five builders that bake
# the Tor node agent with --print-plan, and specs/usr/sbin/hugmesh-tor-reconcile in a
# sandbox node root (no root, no network, no image build):
#   A. no flag: nothing is written and no plan line is printed;
#   B. every malformed value is refused with a --tor-domain message: a missing value,
#      an uppercase or dotted name, a leading dash, a space, 64 characters, a slug
#      given twice;
#   C. with tor on a node role the render writes /etc/hugmesh/tor/domains: comment
#      lines, then one slug per line in flag order, mode 0644, no temp file left; with
#      tor off it warns and writes nothing;
#   D. the baked file is what the node agent reads: hugmesh-tor-reconcile, run over the
#      rendered root, writes one HiddenService stanza per slug and exports each
#      domain's minted hostname next to the primary's;
#   E. the five builders take the flag (PLAN_TOR_DOMAINS in --print-plan in order,
#      "dropped" without tor, nothing without the flag, a bad value refused before the
#      build), document it, and call the render after their tor runlevel block; the
#      builders that bake no Tor agent do not take it;
#   F. the Studio emits --tor-domain for a mesh node image that runs Tor, in table
#      order, by the key directory name the local docker mesh uses, never for the
#      mesh's own domain, a clashing second name, a client image, cloud mode, or an
#      image without Tor; a worklist rpi5 node that gets Tor from the mesh-wide
#      default gets the flag too.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${REPO}/scripts/_tor-domains-lib.sh"
AGENT="${REPO}/specs/usr/sbin/hugmesh-tor-reconcile"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/tor-dom.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
P=0
F=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; F=$((F + 1)); }

for t in bash python3; do command -v "${t}" >/dev/null || { echo "FAIL host lacks ${t}"; exit 1; }; done

# render NAME on|off SLUG... -> rc; the root is ${WORK}/NAME, output in ${WORK}/NAME.out
render() {
    local name="$1" sel="$2"; shift 2
    rm -rf "${WORK:?}/${name}"
    mkdir -p "${WORK}/${name}"
    ( set -u
      err()  { echo "ERR $*" >&2; }
      info() { echo "INFO $*"; }
      warn() { echo "WARN $*"; }
      # shellcheck disable=SC1090
      . "${LIB}"
      for s in "$@"; do tor_domain_add "${s}"; done
      tor_domains_plan_line "${sel}"
      tor_domains_render "${WORK}/${name}" "${sel}" ) > "${WORK}/${name}.out" 2>&1
}
FILE_REL="etc/hugmesh/tor/domains"

echo "== --tor-domain: a Tor domain's onion on a built node (#582) =="

# ── A ─────────────────────────────────────────────────────────────────────────────
render a0 on; rc=$?
{ [ "${rc}" -eq 0 ] && [ -z "$(ls -A "${WORK}/a0")" ] && [ ! -s "${WORK}/a0.out" ]; } \
    && ok "A no flag: nothing written, no plan line" || bad "A no flag wrote or printed something (rc=${rc}): $(cat "${WORK}/a0.out")"

# ── B ─────────────────────────────────────────────────────────────────────────────
refused() {  # refused LABEL SLUG... : the add must exit 1 with a --tor-domain message
    local label="$1" out rc; shift
    out="$( ( err() { echo "ERR $*"; }; . "${LIB}"; for s in "$@"; do tor_domain_add "${s}"; done; echo ACCEPTED ) 2>&1 )"; rc=$?
    if [ "${rc}" -ne 0 ] && [[ "${out}" == *"ERR --tor-domain"* ]] && [[ "${out}" != *ACCEPTED* ]]; then
        ok "B refused: ${label}"
    else
        bad "B not refused: ${label} (rc=${rc}): ${out}"
    fi
}
refused "a missing value" ""
refused "an uppercase slug" "Shop-example"
refused "a dotted name" "shop.example"
refused "a leading dash" "-shop"
refused "a space inside" "shop example"
refused "64 characters" "$(printf 'a%.0s' $(seq 1 64))"
refused "a slash" "a/b"
refused "the same slug twice" "shop-example" "shop-example"
( err() { echo "ERR $*" >&2; exit 1; }; . "${LIB}"; tor_domain_add "$(printf 'a%.0s' $(seq 1 63))"
  tor_domain_add "0shop"; tor_domain_add "b" ) >/dev/null 2>&1 \
    && ok "B accepted: 63 characters, a leading digit, one letter" || bad "B a valid slug was refused"

# ── C ─────────────────────────────────────────────────────────────────────────────
render c on shop-example brandb a-b-example; rc=$?
f="${WORK}/c/${FILE_REL}"
if [ "${rc}" -eq 0 ] && [ -f "${f}" ]; then
    [ "$(grep -v '^#' "${f}")" = "$(printf 'shop-example\nbrandb\na-b-example')" ] \
        && ok "C on: one slug per line, in flag order" || bad "C on: body is '$(grep -v '^#' "${f}")'"
    [ "$(grep -c '^#' "${f}")" -ge 1 ] && ok "C on: the file says where it came from (comment lines)" \
        || bad "C on: no comment line"
    [ "$(stat -c %a "${f}")" = 644 ] && ok "C on: mode 0644" || bad "C on: mode $(stat -c %a "${f}")"
    [ ! -e "${f}.new" ] && ok "C on: no temp file left" || bad "C on: domains.new left behind"
    grep -qx 'PLAN_TOR_DOMAINS=shop-example,brandb,a-b-example' "${WORK}/c.out" \
        && ok "C on: plan line lists the slugs in order" || bad "C on: plan line: $(grep PLAN "${WORK}/c.out")"
else
    bad "C on: render failed or wrote no file (rc=${rc}): $(cat "${WORK}/c.out")"
fi
render c2 off shop-example; rc=$?
{ [ "${rc}" -eq 0 ] && [ ! -e "${WORK}/c2/${FILE_REL}" ] && grep -q '^WARN --tor-domain shop-example: tor is not selected' "${WORK}/c2.out" \
  && grep -qx 'PLAN_TOR_DOMAINS=dropped (tor is not selected on a node role): shop-example' "${WORK}/c2.out"; } \
    && ok "C off: warned, nothing written, plan says dropped" || bad "C off (rc=${rc}): $(cat "${WORK}/c2.out")"

# ── D: the node agent reads the baked file ───────────────────────────────────────
TOOLS="${WORK}/tools"; mkdir -p "${TOOLS}"
for t in basename cat chmod cmp cp cut date dirname find install mkdir mktemp mv rm sort tr head; do
    p="$(command -v "${t}")" || { echo "FAIL host lacks ${t}"; exit 1; }
    ln -s "${p}" "${TOOLS}/${t}"
done
STUB="${WORK}/stub"; mkdir -p "${STUB}"
# rc-service: tor is running; a reload mints a name in every empty HiddenServiceDir.
cat > "${STUB}/rc-service" <<'EOF'
#!/bin/bash
case "$2" in
    status) exit 0 ;;
    reload)
        for d in "${HUGMESH_TOR_ROOT}/var/lib/tor/hugmesh-onion" "${HUGMESH_TOR_ROOT}/var/lib/tor/hugmesh-onion.d"/*/; do
            [ -d "${d}" ] || continue
            [ -s "${d%/}/hostname" ] && continue
            n="$(basename "${d}")"; c=x; case "${n}" in hugmesh-onion) c=p ;; shop-example) c=s ;; brandb) c=b ;; esac
            printf '%s.onion\n' "$(printf "%056d" 0 | tr 0 "${c}")" > "${d%/}/hostname"
        done
        exit 0 ;;
esac
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "${STUB}/tor"
printf '#!/bin/bash\nexit 0\n' > "${STUB}/id"
printf '#!/bin/bash\nexit 0\n' > "${STUB}/chown"
printf '#!/bin/bash\nexit 0\n' > "${STUB}/sleep"
chmod +x "${STUB}"/*
render d on shop-example brandb
R="${WORK}/d"; mkdir -p "${R}/var/log"
env -u RC_SVCNAME HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_WAIT_TRIES=3 PATH="${STUB}:${TOOLS}" \
    /bin/bash "${AGENT}" >/dev/null 2>&1; rc=$?
torrc="${R}/etc/tor/torrc"
if [ "${rc}" -eq 0 ] && [ -f "${torrc}" ]; then
    for s in shop-example brandb; do
        grep -qx "HiddenServiceDir /var/lib/tor/hugmesh-onion.d/${s}" "${torrc}" \
            && ok "D the agent gives '${s}' its own HiddenService stanza" || bad "D no stanza for '${s}'"
    done
    [ "$(grep -c '^HiddenServiceDir ' "${torrc}")" -eq 3 ] && ok "D the primary plus the two domains, nothing more" \
        || bad "D torrc has $(grep -c '^HiddenServiceDir ' "${torrc}") HiddenServiceDir lines"
else
    bad "D the agent failed or wrote no torrc (rc=${rc})"
fi
# The first run wrote the torrc and reloaded (minting the names); a second run, as the
# @reboot cron does, exports them.
env -u RC_SVCNAME HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_WAIT_TRIES=3 PATH="${STUB}:${TOOLS}" \
    /bin/bash "${AGENT}" >/dev/null 2>&1
s_on="$(printf "%056d" 0 | tr 0 s).onion"; b_on="$(printf "%056d" 0 | tr 0 b).onion"
{ [ "$(tr -d '[:space:]' < "${R}/var/lib/hugmesh/tor/shop-example.hostname" 2>/dev/null)" = "${s_on}" ] \
  && [ "$(tr -d '[:space:]' < "${R}/var/lib/hugmesh/tor/brandb.hostname" 2>/dev/null)" = "${b_on}" ] \
  && [ -s "${R}/var/lib/hugmesh/tor/hostname" ]; } \
    && ok "D each domain's minted hostname is exported beside the primary's" \
    || bad "D exports: $(ls "${R}/var/lib/hugmesh/tor" 2>&1 | tr '\n' ' ')"

# ── E ─────────────────────────────────────────────────────────────────────────────
TOR_BUILDERS="build-x86-host-stage4.sh build-rpi5-stage4.sh build-jetson-stage4.sh build-orangepi5-stage4.sh build-orangepi4-lts-stage4.sh"
mkdir -p "${WORK}/cwd"
plan() {  # plan BUILDER ARGS... -> OUT, RC
    local b="$1"; shift
    OUT="$(cd "${WORK}/cwd" && timeout 120 bash "${REPO}/${b}" -w "${WORK}/w" "$@" --print-plan 2>&1)"; RC=$?
    printf '%s\n' "${OUT}" > "${WORK}/plan.txt"
}
for b in ${TOR_BUILDERS}; do
    n="${b#build-}"; n="${n%-stage4.sh}"
    case "${n}" in
        x86-host) ON=(--role backend --with-tor); OFF=(--role backend) ;;
        rpi5)     ON=(--role backend --optional-services tor); OFF=(--role backend) ;;
        jetson)   ON=(--optional-services tor); OFF=() ;;
        orangepi4-lts) ON=(--role frontend --optional-services tor); OFF=(--role frontend) ;;
        *)        ON=(--role backend --optional-services tor); OFF=(--role backend) ;;
    esac
    plan "${b}" "${ON[@]}"
    { [ "${RC}" -eq 0 ] && ! grep -q '^PLAN_TOR_DOMAINS=' "${WORK}/plan.txt"; } \
        && ok "E ${n}: no flag -> no PLAN_TOR_DOMAINS line" || bad "E ${n}: the no-flag plan failed or names domains (rc=${RC})"
    plan "${b}" "${ON[@]}" --tor-domain shop-example --tor-domain brandb
    { [ "${RC}" -eq 0 ] && grep -qx 'PLAN_TOR_DOMAINS=shop-example,brandb' "${WORK}/plan.txt" \
      && grep -q '^PLAN_TOR_ONION=on' "${WORK}/plan.txt"; } \
        && ok "E ${n}: with tor, --tor-domain is in the plan in order" || bad "E ${n}: not in the plan (rc=${RC}): $(grep TOR "${WORK}/plan.txt")"
    plan "${b}" "${OFF[@]}" --tor-domain shop-example
    { [ "${RC}" -eq 0 ] && grep -qx 'PLAN_TOR_DOMAINS=dropped (tor is not selected on a node role): shop-example' "${WORK}/plan.txt"; } \
        && ok "E ${n}: without tor the plan says the slugs are dropped" || bad "E ${n}: without tor (rc=${RC}): $(grep TOR "${WORK}/plan.txt")"
    plan "${b}" "${ON[@]}" --tor-domain shop.example
    { [ "${RC}" -ne 0 ] && grep -q -- "--tor-domain 'shop.example' is not a key directory name" "${WORK}/plan.txt"; } \
        && ok "E ${n}: a bad slug is refused before the build" || bad "E ${n}: a bad slug was not refused (rc=${RC})"
    grep -q -- '--tor-domain SLUG' "${REPO}/${b}" && ok "E ${n}: --help documents the flag" \
        || bad "E ${n}: no --tor-domain in the usage text"
    python3 - "${REPO}/${b}" <<'PY' && ok "E ${n}: the render runs right after the tor runlevel block" \
        || bad "E ${n}: the render call is missing or misplaced"
import re, sys
lines = [l.rstrip("\n") for l in open(sys.argv[1])]
code = [l.split("#", 1)[0] for l in lines]
assert any(re.search(r'source "\$\{SCRIPT_DIR\}/scripts/_tor-domains-lib.sh"', l) for l in code)
blk = next(i for i, l in enumerate(lines)
           if l == "if _tor_node_selected; then" and "TOR_NODE_SERVICES" in lines[i + 1])
end = next(i for i in range(blk, len(lines)) if lines[i] == "fi")
calls = [i for i, l in enumerate(code)
         if re.match(r'^tor_domains_render "\$\{SYSROOT\}" "\$\(_tor_node_selected && echo on \|\| echo off\)"\s*$', l)]
assert len(calls) == 1 and end < calls[0] <= end + 6, (end, calls)
PY
done
for b in "${REPO}"/build-*-stage4.sh; do
    b="$(basename "${b}")"
    case " ${TOR_BUILDERS} " in *" ${b} "*) continue ;; esac
    if grep -q -- '--tor-domain)' "${REPO}/${b}"; then
        bad "E ${b}: a builder with no Tor node agent parses --tor-domain"
    else
        ok "E ${b}: no Tor node agent, no --tor-domain"
    fi
done

# ── F ─────────────────────────────────────────────────────────────────────────────
if PYTHONPATH="${REPO}/studio" python3 - <<'PY'
from hugmesh_studio.core.config import Domain, ImageConfig
from hugmesh_studio.core.worklist import WorklistConfig, WorklistEntry
doms = [Domain(name="own.example", tor=True), Domain(name="shop.example", tor=True),
        Domain(name="plain.example"), Domain(name="a-b.example", tor=True),
        Domain(name="a.b.example", tor=True), Domain(name="a" * 40 + "." + "b" * 40 + ".example", tor=True)]
base = dict(mode="mesh", cluster_domain="own.example", domains=doms)
def flags(cfg):
    a = cfg.to_cli_args()
    return [a[i + 1] for i, x in enumerate(a) if x == "--tor-domain"]
want = ["shop-example", "a-b-example"]
cases = {
    "x86": dict(platform="x86", role="backend", tor_onion_service=True),
    "x86 slug": dict(platform="x86", role="backend", optional_services=["tor"]),
    "rpi5": dict(platform="rpi5", role="backend", optional_services=["tor"]),
    "orangepi5": dict(platform="orangepi5", role="backend", optional_services=["tor"]),
    "orangepi4-lts": dict(platform="orangepi4-lts", role="frontend", optional_services=["tor"]),
    "jetson": dict(platform="jetson", role="edge-ai", tor_onion_service=True),
}
for label, kw in cases.items():
    assert flags(ImageConfig(**base, **kw)) == want, (label, flags(ImageConfig(**base, **kw)))
none = {
    "no tor": dict(platform="x86", role="backend"),
    "a client image": dict(platform="x86", role="laptop", tor_onion_service=True),
    "cloud mode": dict(platform="x86", role="backend", tor_onion_service=True, mode="cloud"),
    "frite": dict(platform="frite", role="desktop"),
}
for label, kw in none.items():
    args = {**base, **kw}
    assert flags(ImageConfig(**args)) == [], (label, flags(ImageConfig(**args)))
assert flags(ImageConfig(platform="x86", role="backend", tor_onion_service=True, mode="mesh",
                         domains=[Domain(name="plain.example")])) == []
# a worklist rpi5 node that gets Tor from the mesh-wide default gets the flag too
got = {e.id: c for e, c in WorklistConfig(
    base=ImageConfig(platform="x86", tor_onion_service=True, **base),
    entries=[WorklistEntry(role="backend", platform="rpi5")]).materialize()}
assert flags(got["backend.rpi5"]) == want, flags(got["backend.rpi5"])
PY
then ok "F the Studio emits --tor-domain for Tor node images only, by key directory name, in order"
else bad "F the Studio's --tor-domain emission is wrong (see the traceback above)"
fi

# ── G: --tor-device, this device's own onion (#1642 part c) ──────────────────────
dev() {  # dev NAME on|off VALUE... -> rc; root ${WORK}/NAME, output ${WORK}/NAME.out
    local name="$1" sel="$2"; shift 2
    rm -rf "${WORK:?}/${name}"; mkdir -p "${WORK}/${name}"
    ( set -u
      err()  { echo "ERR $*" >&2; exit 1; }
      info() { echo "INFO $*"; }
      warn() { echo "WARN $*"; }
      # shellcheck disable=SC1090
      . "${LIB}"
      for v in "$@"; do tor_device_set "${v}"; done
      tor_domains_plan_line "${sel}"
      tor_domains_render "${WORK}/${name}" "${sel}" ) > "${WORK}/${name}.out" 2>&1
}
dev g1 on shop-example; rc=$?
f="${WORK}/g1/etc/hugmesh/tor/device"
{ [ "${rc}" -eq 0 ] && [ "$(grep -v '^#' "${f}" 2>/dev/null)" = shop-example ] && [ "$(stat -c %a "${f}")" = 644 ] \
  && [ ! -e "${f}.new" ] && [ ! -e "${WORK}/g1/${FILE_REL}" ] && grep -qx 'PLAN_TOR_DEVICE=shop-example' "${WORK}/g1.out"; } \
    && ok "G on: the domain slug is baked into /etc/hugmesh/tor/device (0644), the plan names it, no domains file" \
    || bad "G on (rc=${rc}): $(cat "${WORK}/g1.out")"
dev g2 off shop-example; rc=$?
{ [ "${rc}" -eq 0 ] && [ ! -e "${WORK}/g2/etc/hugmesh/tor/device" ] && grep -q '^WARN --tor-device shop-example: tor is not selected' "${WORK}/g2.out" \
  && grep -qx 'PLAN_TOR_DEVICE=dropped (tor is not selected on a node role): shop-example' "${WORK}/g2.out"; } \
    && ok "G off: warned, nothing written, plan says dropped" || bad "G off (rc=${rc}): $(cat "${WORK}/g2.out")"
for v in "" "Shop" "shop.example" "-shop"; do
    dev g3 on "${v}"; rc=$?
    { [ "${rc}" -ne 0 ] && grep -q 'ERR --tor-device' "${WORK}/g3.out" && [ ! -e "${WORK}/g3/etc/hugmesh/tor/device" ]; } \
        && ok "G refused: '${v}'" || bad "G not refused: '${v}' (rc=${rc})"
done
dev g4 on shop brandb; rc=$?
{ [ "${rc}" -ne 0 ] && grep -q 'given twice' "${WORK}/g4.out"; } && ok "G refused: given twice (one onion per device)" || bad "G twice accepted (rc=${rc})"
dev g5 on default; [ "$(grep -v '^#' "${WORK}/g5/etc/hugmesh/tor/device" 2>/dev/null)" = default ] \
    && ok "G accepted: default (the mesh's own brand)" || bad "G default refused"
for b in ${TOR_BUILDERS}; do
    n="${b#build-}"; n="${n%-stage4.sh}"
    case "${n}" in
        x86-host) ON=(--role backend --with-tor); OFF=(--role backend) ;;
        rpi5)     ON=(--role backend --optional-services tor); OFF=(--role backend) ;;
        jetson)   ON=(--optional-services tor); OFF=() ;;
        orangepi4-lts) ON=(--role frontend --optional-services tor); OFF=(--role frontend) ;;
        *)        ON=(--role backend --optional-services tor); OFF=(--role backend) ;;
    esac
    plan "${b}" "${ON[@]}" --tor-device shop-example
    { [ "${RC}" -eq 0 ] && grep -qx 'PLAN_TOR_DEVICE=shop-example' "${WORK}/plan.txt"; } \
        && ok "G ${n}: with tor, --tor-device is in the plan" || bad "G ${n}: not in the plan (rc=${RC}): $(grep TOR "${WORK}/plan.txt")"
    plan "${b}" "${OFF[@]}" --tor-device shop-example
    { [ "${RC}" -eq 0 ] && grep -qx 'PLAN_TOR_DEVICE=dropped (tor is not selected on a node role): shop-example' "${WORK}/plan.txt"; } \
        && ok "G ${n}: without tor the plan says it is dropped" || bad "G ${n}: without tor (rc=${RC}): $(grep TOR "${WORK}/plan.txt")"
    plan "${b}" "${ON[@]}" --tor-device shop.example
    { [ "${RC}" -ne 0 ] && grep -q -- "--tor-device 'shop.example' is not a domain key directory name" "${WORK}/plan.txt"; } \
        && ok "G ${n}: a bad slug is refused before the build" || bad "G ${n}: a bad slug was not refused (rc=${RC})"
    grep -q -- '--tor-device SLUG' "${REPO}/${b}" && ok "G ${n}: --help documents the flag" || bad "G ${n}: no --tor-device in the usage text"
done

echo "tor-domains-bake: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
