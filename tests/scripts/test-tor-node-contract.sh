#!/usr/bin/env bash
# test-tor-node-contract.sh — the NODE Tor contract, end to end, offline
# (hugmesh-generator#583; decision 70 = B and 68 = A on #347).
#
# WHAT IT PINS, AND HOW (nothing is built, booted or started; no root, no network):
#
#   A. specs/usr/sbin/hugmesh-tor-reconcile — the REAL agent, run against a sandbox
#      root (HUGMESH_TOR_ROOT) with rc-service / tor / id / chown / sleep stubbed on a
#      HERMETIC PATH (a curated tool dir, so the host's own OpenRC can never answer).
#      Decision 70 = B links the distro `tor` service TOO, so the agent must converge a
#      tor that OpenRC may already have started: reload (never restart, never a second
#      start) on a torrc change, nothing when unchanged, start only when stopped,
#      restart only when OpenRC says crashed — and, run as the BOOT ONESHOT
#      (RC_SVCNAME=hugmesh-tor-reconcile), never start/restart at all (a nested start
#      would wait on the oneshot's own OpenRC lock) and never wait for a hostname a
#      stopped tor cannot mint; wait for and export a cold-boot keypair on the cron
#      path; verify the candidate torrc BEFORE it replaces the live one (0644, no
#      candidate left behind); keep the state dirs 0700; refuse a malformed upstream
#      (trim, never fold inner whitespace; a last line without a newline counts);
#      render one extra
#      HiddenService stanza per /etc/hugmesh/tor/domains slug and withdraw the export
#      (never the key) of a slug that is removed.
#   B. both stage4 builders — `--print-plan` across node and client roles
#      (PLAN_TOR_ONION), then the REAL gate code executed: rpi5's
#      resolve_stage4_packages() and both builders' runlevel blocks and x86's PKGS
#      line, extracted from the builder and run in a sandbox. Their package/service
#      lists must EQUAL specs/cluster/optional-services.yaml's tor nodePackages /
#      nodeServices (this suite is those fields' consumer), and the agent's default
#      upstream must equal torHiddenServiceUpstream. Static pins keep every tor gate
#      routed through the ONE predicate (_tor_node_selected), so no bare
#      `_opt_selected tor` gate can come back.
#   C. specs/usr/lib/hugmesh/go-live-providers.sh — the tor-onion card states what a
#      node publishes (HTTPS on :443, cluster-domain certificate), never :80/http, and
#      lists per-domain onions.
#   D. tests/qemu/assertions.sh — assert_tor_node_contract() extracted and driven
#      against FIXTURE root trees (the role_topology_test.sh pattern), live half
#      included via ${_R}/proc and a stubbed rc-service. Every leg matches the
#      VERDICT and the message together.
#
# WHAT IT CANNOT PROVE: a booted node. No QEMU guest or Pi has run a tor-selected
# image with this contract; that is awaiting a live run.
#
#   bash tests/scripts/test-tor-node-contract.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AGENT="${REPO}/specs/usr/sbin/hugmesh-tor-reconcile"
X86="${REPO}/build-x86-host-stage4.sh"
RPI5="${REPO}/build-rpi5-stage4.sh"
# The three builders that gained the Tor onion with hugmesh-generator#579 (section F).
OPI5="${REPO}/build-orangepi5-stage4.sh"
OPI4="${REPO}/build-orangepi4-lts-stage4.sh"
JETSON="${REPO}/build-jetson-stage4.sh"
TORLIB="${REPO}/scripts/_tor-node-bake-lib.sh"
REG="${REPO}/specs/cluster/optional-services.yaml"
GOLIVE="${REPO}/specs/usr/lib/hugmesh/go-live-providers.sh"
ASSERTIONS="${REPO}/tests/qemu/assertions.sh"
for f in "${AGENT}" "${X86}" "${RPI5}" "${OPI5}" "${OPI4}" "${JETSON}" "${TORLIB}" "${REG}" "${GOLIVE}" "${ASSERTIONS}"; do
    [ -f "${f}" ] || { echo "FAIL missing ${f}"; exit 1; }
done

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
# has TEXT NEEDLE / hasnt TEXT NEEDLE — fixed-string, drained (no `| grep -q`).
has()   { printf '%s\n' "$1" | grep -F -- "$2" >/dev/null; }
hasnt() { ! has "$1" "$2"; }

HUP_PID=""
# NEVER `kill 0` — that signals the whole process group, this suite included.
WORK="$(mktemp -d)"; trap '[ -n "${HUP_PID}" ] && kill "${HUP_PID}" 2>/dev/null; rm -rf "${WORK}"' EXIT

# ── the registry's tor entry (the contract's declared side) ───────────────────
REG_OUT="$(python3 - "${REG}" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
t = [s for s in d["spec"]["services"] if s["slug"] == "tor"][0]
print(" ".join(t["nodePackages"]))
print(" ".join(t["nodeServices"]))
print(t["torHiddenServiceUpstream"])
PY
)" || { echo "FAIL cannot read the tor entry of ${REG}"; exit 1; }
REG_PKGS="$(sed -n 1p <<<"${REG_OUT}")"
REG_SVCS="$(sed -n 2p <<<"${REG_OUT}")"
REG_UP="$(sed -n 3p <<<"${REG_OUT}")"
WANT_ON="on packages=${REG_PKGS} services=${REG_SVCS}"
echo "== registry: nodePackages='${REG_PKGS}' nodeServices='${REG_SVCS}' upstream='${REG_UP}' =="
[ "${REG_SVCS}" = "tor hugmesh-tor-reconcile" ] \
    && ok "registry: nodeServices is [tor, hugmesh-tor-reconcile] (decision 70 = B: the distro tor service is linked too)" \
    || bad "registry: nodeServices is '${REG_SVCS}', want 'tor hugmesh-tor-reconcile' (decision 70 = B)"

# ═════════════════════════════ A. the reconcile agent ═════════════════════════
echo "== A. hugmesh-tor-reconcile convergence (stubbed OpenRC, hermetic PATH) =="
TOOLS="${WORK}/tools"; mkdir -p "${TOOLS}"
for t in basename cat chmod cmp cp date dirname install mkdir mktemp mv rm sort tr; do
    p="$(command -v "${t}")" || { echo "FAIL host lacks ${t}"; exit 1; }
    ln -s "${p}" "${TOOLS}/${t}"
done
# setsid (util-linux) is what the boot oneshot detaches its export waiter with; the
# agent falls back to a trap+exec subshell without it, and the legs below hold
# either way.
p="$(command -v setsid 2>/dev/null)" && ln -s "${p}" "${TOOLS}/setsid"
STUB="${WORK}/stub"; mkdir -p "${STUB}"
# rc-service: logs its argv; `status` exits with the code in $STATE_DIR/status,
# `reload` with the one in $STATE_DIR/reload (default 0), everything else 0.
cat > "${STUB}/rc-service" <<'EOF'
#!/bin/bash
echo "$*" >> "${STATE_DIR}/rc.log"
case "$2" in
    status) exit "$(cat "${STATE_DIR}/status" 2>/dev/null || echo 3)" ;;
    reload) exit "$(cat "${STATE_DIR}/reload" 2>/dev/null || echo 0)" ;;
esac
exit 0
EOF
cat > "${STUB}/tor" <<'EOF'
#!/bin/bash
echo "$*" >> "${STATE_DIR}/tor.log"
echo "tor $*" >> "${STATE_DIR}/seq.log"
exit "$(cat "${STATE_DIR}/verify" 2>/dev/null || echo 0)"
EOF
cat > "${STUB}/id" <<'EOF'
#!/bin/bash
[ -f "${STATE_DIR}/no-tor-user" ] && exit 1
exit 0
EOF
# chown: records its argv in the shared sequence log (with tor's), so a leg can
# tell WHAT was handed to tor:tor and whether that happened BEFORE the verify.
printf '#!/bin/bash\necho "chown $*" >> "${STATE_DIR}/seq.log"\nexit 0\n' > "${STUB}/chown"
# sleep: logs each call; with $STATE_DIR/mint-at = N and $STATE_DIR/mint-file = PATH,
# the Nth sleep writes ONION_LATE into PATH — tor minting a key mid-wait.
cat > "${STUB}/sleep" <<'EOF'
#!/bin/bash
echo sleep >> "${STATE_DIR}/sleep.log"
if [ -f "${STATE_DIR}/mint-at" ]; then
    _n=0; while IFS= read -r _x; do _n=$((_n + 1)); done < "${STATE_DIR}/sleep.log"
    [ "${_n}" -ge "$(cat "${STATE_DIR}/mint-at")" ] && echo "${ONION_LATE}" > "$(cat "${STATE_DIR}/mint-file")"
fi
exit 0
EOF
chmod +x "${STUB}"/*
NORC="${WORK}/norc"; mkdir -p "${NORC}"   # the same stubs minus rc-service
for t in tor id chown sleep; do ln -s "${STUB}/${t}" "${NORC}/${t}"; done

ONION_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.onion"
ONION_G="gggggggggggggggggggggggggggggggggggggggggggggggggggggggg.onion"
ONION_S="ssssssssssssssssssssssssssssssssssssssssssssssssssssssss.onion"
ONION_LATE="llllllllllllllllllllllllllllllllllllllllllllllllllllllll.onion"
export ONION_LATE

# fresh_root NAME — a sandbox node root with the primary keypair already minted
# (so the agent never waits) and an empty state dir for the stubs.
fresh_root() {
    R="${WORK}/node-$1"; STATE_DIR="${WORK}/state-$1"
    mkdir -p "${R}/var/lib/tor/hugmesh-onion" "${R}/var/log" "${STATE_DIR}"
    echo "${ONION_A}" > "${R}/var/lib/tor/hugmesh-onion/hostname"
    export STATE_DIR
}
# fresh_cold NAME — the same, but NO keypair minted yet (a true first boot).
fresh_cold() {
    fresh_root "$1"; rm -f "${R}/var/lib/tor/hugmesh-onion/hostname"
}
# run_agent [PATHDIR] — the real agent under a hermetic PATH, as the CRON / by-hand
# path (RC_SVCNAME removed, whatever the host has); records its exit code.
run_agent() {
    local pd
    pd="${1:-${STUB}}"
    env -u RC_SVCNAME HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_WAIT_TRIES=2 STATE_DIR="${STATE_DIR}" \
        PATH="${pd}:${TOOLS}" /bin/bash "${AGENT}" >/dev/null 2>&1
    AGENT_RC=$?
}
# run_boot — the same agent as openrc-run's boot oneshot runs it (RC_SVCNAME set).
run_boot() {
    RC_SVCNAME=hugmesh-tor-reconcile HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_WAIT_TRIES=2 STATE_DIR="${STATE_DIR}" \
        PATH="${STUB}:${TOOLS}" /bin/bash "${AGENT}" >/dev/null 2>&1
    AGENT_RC=$?
}
mode_of() { stat -c %a "$1" 2>/dev/null; }
no_candidate() { ! ls -A "${R}/etc/tor/" 2>/dev/null | grep -F 'torrc.hugmesh.' >/dev/null; }
rc_log()  { cat "${STATE_DIR}/rc.log" 2>/dev/null; }
torrc()   { cat "${R}/etc/tor/torrc" 2>/dev/null; }
agent_log() { cat "${R}/var/log/hugmesh-tor-reconcile.log" 2>/dev/null; }

# A1 — stopped tor, no torrc yet (first boot): write + start, never restart/reload.
fresh_root a1; echo 3 > "${STATE_DIR}/status"; run_agent
[ "${AGENT_RC}" -eq 0 ] && ok "A1 agent exits 0" || bad "A1 agent exited ${AGENT_RC}"
has "$(torrc)" "HiddenServicePort 443 ${REG_UP}" \
    && ok "A1 torrc publishes HiddenServicePort 443 -> the registry's upstream (${REG_UP})" \
    || { bad "A1 torrc lacks 'HiddenServicePort 443 ${REG_UP}'"; torrc | sed 's/^/      | /'; }
has "$(torrc)" "HiddenServiceDir /var/lib/tor/hugmesh-onion" \
    && ok "A1 torrc paths are the NODE's (the test root never leaks into the torrc)" \
    || bad "A1 torrc HiddenServiceDir is not the node path"
hasnt "$(torrc)" "${R}" && ok "A1 no sandbox prefix inside the torrc" || bad "A1 the sandbox prefix leaked into the torrc"
has "$(rc_log)" "tor start" && ok "A1 stopped tor -> rc-service tor start" || bad "A1 stopped tor was not started (rc.log: $(rc_log | tr '\n' ';'))"
hasnt "$(rc_log)" "restart" && hasnt "$(rc_log)" "reload" \
    && ok "A1 no restart/reload of a stopped tor" || bad "A1 unexpected restart/reload: $(rc_log | tr '\n' ';')"
has "$(cat "${STATE_DIR}/tor.log" 2>/dev/null)" "--verify-config -f ${R}/etc/tor/torrc.hugmesh." \
    && ok "A1 the CANDIDATE file is verified (tor --verify-config -f <candidate>), not the live torrc" \
    || bad "A1 verify did not target the candidate: $(cat "${STATE_DIR}/tor.log" 2>/dev/null)"
[ "$(cat "${R}/var/lib/hugmesh/tor/hostname" 2>/dev/null)" = "${ONION_A}" ] \
    && ok "A1 primary hostname exported to /var/lib/hugmesh/tor/hostname" || bad "A1 primary hostname not exported"
[ ! -e "${STATE_DIR}/sleep.log" ] && ok "A1 no hostname wait when the key is already minted" || bad "A1 slept although the hostname existed"
ls "${R}/etc/tor/" | grep -F 'torrc.hugmesh.' >/dev/null && bad "A1 a candidate torrc was left behind" || ok "A1 no candidate file left behind"
[ "$(mode_of "${R}/etc/tor/torrc")" = 644 ] && ok "A1 installed torrc is 0644 (tor re-reads it as tor:tor on SIGHUP)" \
    || bad "A1 installed torrc mode is '$(mode_of "${R}/etc/tor/torrc")', want 644"
[ "$(mode_of "${R}/var/lib/tor/hugmesh-onion")" = 700 ] && [ "$(mode_of "${R}/var/lib/tor/data")" = 700 ] \
    && ok "A1 HiddenServiceDir + DataDirectory are 0700 (Tor refuses a group/world-readable HS dir)" \
    || bad "A1 state dir modes: hs='$(mode_of "${R}/var/lib/tor/hugmesh-onion")' data='$(mode_of "${R}/var/lib/tor/data")', want 700"

# A1b — the DataDirectory's PARENT. An ARM image packed with every owner forced to
# root shipped /var/lib/tor root:root 0750; tor setuids to `tor` before checking its
# DataDirectory, so `tor --verify-config` failed and tor never started (2026-11-04,
# reproduced with the image's own tor under qemu-user). The agent must hand
# /var/lib/tor to tor:tor at the ebuild's 0750, and do it BEFORE the verify.
_seq="$(cat "${STATE_DIR}/seq.log" 2>/dev/null)"
_n_own="$(printf '%s\n' "${_seq}" | grep -n -x -F "chown tor:tor ${R}/var/lib/tor" | head -1 | cut -d: -f1)"
_n_ver="$(printf '%s\n' "${_seq}" | grep -n -F -- "tor --verify-config" | head -1 | cut -d: -f1)"
[ -n "${_n_own}" ] && ok "A1b /var/lib/tor itself (the DataDirectory's parent) is chowned tor:tor" \
    || { bad "A1b /var/lib/tor was never chowned tor:tor — a root-owned parent makes tor refuse its DataDirectory"; printf '%s\n' "${_seq}" | sed 's/^/      | /'; }
[ -n "${_n_own}" ] && [ -n "${_n_ver}" ] && [ "${_n_own}" -lt "${_n_ver}" ] \
    && ok "A1b ...and before the candidate is verified (the verify runs as tor and needs it)" \
    || bad "A1b the /var/lib/tor chown (line ${_n_own:-none}) does not precede the verify (line ${_n_ver:-none})"
[ "$(mode_of "${R}/var/lib/tor")" = 750 ] && ok "A1b /var/lib/tor is 0750 (net-vpn/tor's fperms)" \
    || bad "A1b /var/lib/tor mode is '$(mode_of "${R}/var/lib/tor")', want 750"

# A2 — the same node again, tor running, nothing changed: a pure no-op.
: > "${STATE_DIR}/rc.log"; echo 0 > "${STATE_DIR}/status"
cp "${R}/etc/tor/torrc" "${WORK}/a2.before"; run_agent
[ "$(rc_log)" = "tor status" ] \
    && ok "A2 running + unchanged torrc -> only 'rc-service tor status' (no start/restart/reload)" \
    || bad "A2 running + unchanged torrc made calls: $(rc_log | tr '\n' ';')"
cmp -s "${WORK}/a2.before" "${R}/etc/tor/torrc" && ok "A2 torrc byte-identical on a re-run" || bad "A2 torrc changed on an idempotent re-run"
no_candidate && ok "A2 an unchanged run leaves no candidate torrc in /etc/tor" || bad "A2 a candidate torrc was left behind by an unchanged run"

# A3 — running tor, upstream override changes the torrc: reload exactly once.
: > "${STATE_DIR}/rc.log"; mkdir -p "${R}/etc/hugmesh/tor"
printf '# staged by the operator\n\n  10.0.0.7:443  \n' > "${R}/etc/hugmesh/tor/upstream"
run_agent
has "$(torrc)" "HiddenServicePort 443 10.0.0.7:443" && ok "A3 upstream override honoured (first non-comment line, whitespace stripped)" \
    || bad "A3 upstream override not in torrc"
[ "$(rc_log | grep -c -F 'tor reload')" -eq 1 ] && ok "A3 running + changed torrc -> exactly one 'rc-service tor reload'" \
    || bad "A3 want one reload: $(rc_log | tr '\n' ';')"
hasnt "$(rc_log)" "restart" && hasnt "$(rc_log)" "tor start" \
    && ok "A3 a running tor is never restarted or started again" || bad "A3 restart/start on a running tor: $(rc_log | tr '\n' ';')"

# A4 — reload refused by OpenRC: fall back to SIGHUP on the pidfile's pid.
fresh_root a4; echo 0 > "${STATE_DIR}/status"; echo 1 > "${STATE_DIR}/reload"
HUP_MARK="${WORK}/a4.hup"
# env --default-signal=HUP: a suite started under `nohup`, or from a detached/backgrounded
# harness, inherits SIGHUP as IGNORED, and bash cannot trap a signal that was ignored on
# entry -- so the stand-in daemon below would never see the agent's HUP and A4 failed.
env --default-signal=HUP bash -c 'trap "echo got > '"${HUP_MARK}"'; exit 0" HUP; while :; do sleep 0.1; done' &
HUP_PID=$!
mkdir -p "${R}/run/tor"; echo "${HUP_PID}" > "${R}/run/tor/tor.pid"
run_agent
for _i in 1 2 3 4 5 6 7 8 9 10; do [ -e "${HUP_MARK}" ] && break; /bin/sleep 0.1; done
[ -e "${HUP_MARK}" ] && ok "A4 reload refused -> kill -HUP <pidfile pid> reached the daemon" || bad "A4 no SIGHUP fallback"
kill "${HUP_PID}" 2>/dev/null; HUP_PID=""

# A5 — OpenRC says crashed (status 32): restart, nothing else.
fresh_root a5; echo 32 > "${STATE_DIR}/status"; run_agent
has "$(rc_log)" "tor restart" && hasnt "$(rc_log)" "tor start" \
    && ok "A5 crashed tor -> rc-service tor restart (and no plain start)" || bad "A5 crashed: $(rc_log | tr '\n' ';')"

# A6 — candidate fails verification: the live torrc is left untouched, no service call.
fresh_root a6; mkdir -p "${R}/etc/tor"; echo "OLD-WORKING-TORRC" > "${R}/etc/tor/torrc"
echo 0 > "${STATE_DIR}/status"; echo 1 > "${STATE_DIR}/verify"; run_agent
[ "$(torrc)" = "OLD-WORKING-TORRC" ] && ok "A6 a candidate that fails --verify-config never replaces the live torrc" \
    || bad "A6 live torrc was overwritten by an unverified candidate"
hasnt "$(rc_log)" "reload" && hasnt "$(rc_log)" "start" && ok "A6 no reload/start after a failed verify" \
    || bad "A6 service touched after a failed verify: $(rc_log | tr '\n' ';')"
[ "${AGENT_RC}" -eq 0 ] && ok "A6 still exits 0 (fail-soft)" || bad "A6 exit ${AGENT_RC}"
no_candidate && ok "A6 the rejected candidate is removed (nothing left in /etc/tor)" || bad "A6 a rejected candidate torrc was left in /etc/tor"

# A7 — malformed upstream lines are refused (written verbatim into the torrc otherwise).
for bogus in '1.2.3.4' 'host:443;HiddenServiceDir' 'host/x:443' 'a:99999999' ':443' 'host:443#x' '10.0.0.7 :443' '10.0.0.7:4 43'; do
    fresh_root a7; mkdir -p "${R}/etc/hugmesh/tor"; printf '%s\n' "${bogus}" > "${R}/etc/hugmesh/tor/upstream"
    run_agent
    if has "$(torrc)" "HiddenServicePort 443 ${REG_UP}" && [ "$(torrc | grep -c '^HiddenServicePort')" -eq 1 ]; then
        ok "A7 malformed upstream '${bogus}' refused, default kept"
    else
        bad "A7 malformed upstream '${bogus}' reached the torrc"; torrc | grep '^HiddenService' | sed 's/^/      | /'
    fi
done
fresh_root a7b; mkdir -p "${R}/etc/hugmesh/tor"; echo '[fd00::7]:8443' > "${R}/etc/hugmesh/tor/upstream"; run_agent
has "$(torrc)" "HiddenServicePort 443 [fd00::7]:8443" && ok "A7 a bracketed IPv6 host:port is accepted" || bad "A7 IPv6 upstream refused"
fresh_root a7c; mkdir -p "${R}/etc/hugmesh/tor"; printf '\t10.0.0.9:443' > "${R}/etc/hugmesh/tor/upstream"; run_agent
has "$(torrc)" "HiddenServicePort 443 10.0.0.9:443" && ok "A7 an upstream file whose only line has NO trailing newline (and a leading tab) is honoured" \
    || bad "A7 upstream without a trailing newline ignored"

# A8 — per-domain onions (decision 68 = A).
fresh_root a8; echo 0 > "${STATE_DIR}/status"; mkdir -p "${R}/etc/hugmesh/tor"
printf '  games  \n# comment\nBad_Slug\n\nshop.example\nmy domain\ngames\n-x\nshop' > "${R}/etc/hugmesh/tor/domains"
mkdir -p "${R}/var/lib/tor/hugmesh-onion.d/games" "${R}/var/lib/tor/hugmesh-onion.d/shop"
echo "${ONION_G}" > "${R}/var/lib/tor/hugmesh-onion.d/games/hostname"
echo "${ONION_S}" > "${R}/var/lib/tor/hugmesh-onion.d/shop/hostname"
run_agent
[ "$(torrc | grep -c '^HiddenServiceDir ')" -eq 3 ] && ok "A8 primary + 2 valid, trimmed, de-duplicated domain stanzas (invalid slugs dropped; a last line without a newline counts)" \
    || { bad "A8 want 3 HiddenServiceDir lines"; torrc | grep '^HiddenService' | sed 's/^/      | /'; }
has "$(torrc)" "HiddenServiceDir /var/lib/tor/hugmesh-onion.d/games" && has "$(torrc)" "HiddenServiceDir /var/lib/tor/hugmesh-onion.d/shop" \
    && ok "A8 each domain has its own HiddenServiceDir" || bad "A8 domain HiddenServiceDir missing"
[ "$(torrc | grep -c "^HiddenServicePort 443 ${REG_UP}\$")" -eq 3 ] && ok "A8 every onion fronts the SAME upstream" || bad "A8 domain stanza upstream differs"
hasnt "$(torrc)" "Bad_Slug" && hasnt "$(torrc)" "onion.d/-x" && ok "A8 invalid slugs never reach the torrc" || bad "A8 invalid slug in torrc"
hasnt "$(torrc)" "shop.example" && hasnt "$(torrc)" "mydomain" && hasnt "$(torrc)" "my domain" \
    && ok "A8 a dotted slug and a slug with inner whitespace are refused (never folded to 'mydomain')" || bad "A8 a dotted or whitespace-folded slug reached the torrc"
[ "$(mode_of "${R}/var/lib/tor/hugmesh-onion.d/games")" = 700 ] && [ "$(mode_of "${R}/var/lib/tor/hugmesh-onion.d")" = 700 ] \
    && ok "A8 per-domain HiddenServiceDirs are 0700" || bad "A8 per-domain HS dir mode '$(mode_of "${R}/var/lib/tor/hugmesh-onion.d/games")'"
[ "$(cat "${R}/var/lib/hugmesh/tor/games.hostname" 2>/dev/null)" = "${ONION_G}" ] && [ "$(cat "${R}/var/lib/hugmesh/tor/shop.hostname" 2>/dev/null)" = "${ONION_S}" ] \
    && ok "A8 each domain onion exported to <slug>.hostname" || bad "A8 domain hostname exports missing"
[ "$(cat "${R}/var/lib/hugmesh/tor/hostname" 2>/dev/null)" = "${ONION_A}" ] && ok "A8 primary export unchanged by the domain list" || bad "A8 primary export disturbed"
has "$(rc_log)" "tor reload" && ok "A8 adding domain stanzas to a running tor reloads it" || bad "A8 no reload after the domain change"
printf 'games\n' > "${R}/etc/hugmesh/tor/domains"; : > "${STATE_DIR}/rc.log"; run_agent
[ ! -e "${R}/var/lib/hugmesh/tor/shop.hostname" ] && ok "A8 removed domain's export withdrawn" || bad "A8 stale shop.hostname still exported"
[ -s "${R}/var/lib/tor/hugmesh-onion.d/shop/hostname" ] && ok "A8 removed domain's KEY material kept (custody: re-adding restores the same onion)" \
    || bad "A8 the removed domain's key directory was deleted"
[ -e "${R}/var/lib/hugmesh/tor/games.hostname" ] && [ -e "${R}/var/lib/hugmesh/tor/hostname" ] \
    && ok "A8 remaining exports intact" || bad "A8 a kept export was withdrawn"
# every domain removed (the file emptied): every <slug>.hostname goes, the primary stays.
: > "${R}/etc/hugmesh/tor/domains"; run_agent
n_dom="$(ls "${R}/var/lib/hugmesh/tor/" | grep -c -E '[.]hostname$')"
[ "${n_dom}" -eq 0 ] && [ -s "${R}/var/lib/hugmesh/tor/hostname" ] \
    && ok "A8 all domains removed -> every per-domain export withdrawn, primary kept" || bad "A8 all domains removed: ${n_dom} per-domain export(s) left, primary $( [ -s "${R}/var/lib/hugmesh/tor/hostname" ] && echo kept || echo GONE)"
[ "$(torrc | grep -c '^HiddenServiceDir ')" -eq 1 ] && ok "A8 all domains removed -> only the primary stanza remains" || bad "A8 domain stanzas left after the list was emptied"

# A9 — no tor user (net-vpn/tor absent): inert, no torrc, no service call.
fresh_root a9; touch "${STATE_DIR}/no-tor-user"; run_agent
[ ! -e "${R}/etc/tor/torrc" ] && [ -z "$(rc_log)" ] && [ "${AGENT_RC}" -eq 0 ] \
    && ok "A9 no tor user -> inert (no torrc, no rc-service call, exit 0)" || bad "A9 agent acted without a tor user"

# A10 — no OpenRC at all: never exec a daemon; HUP a live pidfile tor on change.
fresh_root a10; run_agent "${NORC}"
has "$(agent_log)" "no OpenRC to start it" && [ ! -e "${STATE_DIR}/rc.log" ] \
    && ok "A10 no OpenRC + no running tor -> left stopped (the agent never starts a daemon itself)" \
    || bad "A10 unexpected: $(agent_log | tail -2 | tr '\n' ';')"
n_other="$(grep -c -v -F -- '--verify-config' "${STATE_DIR}/tor.log" 2>/dev/null)"
[ -s "${STATE_DIR}/tor.log" ] && [ "${n_other:-0}" -eq 0 ] \
    && ok "A10 tor was only ever invoked for --verify-config (never exec'd as a daemon)" || bad "A10 tor invoked outside --verify-config: $(cat "${STATE_DIR}/tor.log" 2>/dev/null)"

# A11 — BOOT ONESHOT, first boot (tor stopped, no key yet): write the torrc, but never
# `rc-service tor start` (a nested start waits on this oneshot's own OpenRC lock for
# 60 s — tor is `iafter` it) and never wait IN the oneshot for a hostname a stopped
# tor cannot mint. Instead it leaves a detached export WAITER behind (2026-11-04:
# before it, the first export was the @reboot cron's run after `sleep 90`, and the
# QEMU proof run graded both rpi5 nodes "no v3 onion" for their first minutes).
# The waiter polls through the same stubbed `sleep`; mint-at=2 makes the second poll
# mint the key, so a deterministic "tor minted it while the waiter was polling".
# The oneshot's own exit must not wait on it: its sleeps happen AFTER run_boot
# returns (the waiter is still running when the oneshot's rc is read).
fresh_cold a11; echo 3 > "${STATE_DIR}/status"
echo 2 > "${STATE_DIR}/mint-at"; echo "${R}/var/lib/tor/hugmesh-onion/hostname" > "${STATE_DIR}/mint-file"
HUGMESH_TOR_EXPORT_WAIT_TRIES=6 run_boot
[ "${AGENT_RC}" -eq 0 ] && has "$(torrc)" "HiddenServicePort 443 ${REG_UP}" && ok "A11 boot oneshot: verified torrc written, exit 0" || bad "A11 boot oneshot: rc=${AGENT_RC}, torrc missing"
[ "$(rc_log)" = "tor status" ] && ok "A11 boot oneshot + stopped tor -> only 'rc-service tor status' (no nested start: OpenRC starts tor next)" \
    || bad "A11 boot oneshot made service calls: $(rc_log | tr '\n' ';')"
has "$(agent_log)" "leaves the start to OpenRC" && ok "A11 boot oneshot logs why it did not start tor" || bad "A11 no log line for the deferred start"
has "$(agent_log)" "export waiter pid" && ok "A11 boot oneshot leaves a detached export waiter behind and logs its pid + bound" || bad "A11 no export waiter spawned on a cold first boot"
_wp="$(tr -d '[:space:]' < "${R}/run/hugmesh-tor-export-wait.pid" 2>/dev/null)"
_exp=""; for _i in $(seq 1 300); do _exp="$(cat "${R}/var/lib/hugmesh/tor/hostname" 2>/dev/null)"; [ -n "${_exp}" ] && break; /bin/sleep 0.1; done
[ "${_exp}" = "${ONION_LATE}" ] && ok "A11 the key tor mints after the oneshot exited is exported by the waiter (no second agent run, no cron)" \
    || bad "A11 first-boot export missing or wrong: '${_exp}' (waiter pid '${_wp}', log: $(agent_log | tr '\n' ';'))"
for _i in $(seq 1 300); do [ -e "${R}/run/hugmesh-tor-export-wait.pid" ] || break; /bin/sleep 0.1; done
[ ! -e "${R}/run/hugmesh-tor-export-wait.pid" ] && has "$(agent_log)" "export waiter: first-boot hostname(s) exported after" \
    && ok "A11 the waiter exits once exported (pidfile removed, export logged)" || bad "A11 waiter did not finish: pidfile $( [ -e "${R}/run/hugmesh-tor-export-wait.pid" ] && echo present || echo gone ), log: $(agent_log | tr '\n' ';')"
[ "$(rc_log)" = "tor status" ] && [ "$(grep -c -v -F -- '--verify-config' "${STATE_DIR}/tor.log" 2>/dev/null)" -eq 0 ] \
    && ok "A11 the waiter touched neither the service nor tor (one 'tor status', from the oneshot)" || bad "A11 the waiter made service/tor calls: $(rc_log | tr '\n' ';') / $(cat "${STATE_DIR}/tor.log" 2>/dev/null | tr '\n' ';')"
# A11b — the waiter is BOUNDED: tor never mints -> it gives up after
# HUGMESH_TOR_EXPORT_WAIT_TRIES polls, logs that, exports nothing, and the pidfile goes.
fresh_cold a11b; echo 3 > "${STATE_DIR}/status"
HUGMESH_TOR_EXPORT_WAIT_TRIES=3 run_boot
for _i in $(seq 1 300); do [ -e "${R}/run/hugmesh-tor-export-wait.pid" ] || break; /bin/sleep 0.1; done
[ "$(grep -c . "${STATE_DIR}/sleep.log" 2>/dev/null)" = 3 ] && [ ! -e "${R}/var/lib/hugmesh/tor/hostname" ] \
    && has "$(agent_log)" "export waiter: tor did not mint every onion hostname within 6s" && [ ! -e "${R}/run/hugmesh-tor-export-wait.pid" ] \
    && ok "A11b a key that never appears: the waiter polls HUGMESH_TOR_EXPORT_WAIT_TRIES times (3), gives up loudly, exports nothing, cleans its pidfile" \
    || bad "A11b waiter bound: sleeps=$(grep -c . "${STATE_DIR}/sleep.log" 2>/dev/null) export=$( [ -e "${R}/var/lib/hugmesh/tor/hostname" ] && echo present || echo none ) pidfile=$( [ -e "${R}/run/hugmesh-tor-export-wait.pid" ] && echo present || echo gone ) log: $(agent_log | tr '\n' ';')"
# A11c — one waiter at a time: a live pidfile is respected, a stale one is not.
fresh_cold a11c; echo 3 > "${STATE_DIR}/status"; mkdir -p "${R}/run"
( trap '' TERM; while [ ! -e "${STATE_DIR}/release" ]; do /bin/sleep 0.1; done ) & _live=$!
echo "${_live}" > "${R}/run/hugmesh-tor-export-wait.pid"
HUGMESH_TOR_EXPORT_WAIT_TRIES=3 run_boot
has "$(agent_log)" "already running — not starting another" && [ "$(tr -d '[:space:]' < "${R}/run/hugmesh-tor-export-wait.pid")" = "${_live}" ] \
    && ok "A11c a live export waiter is not duplicated (pidfile ${_live} respected)" || bad "A11c duplicated or clobbered a live waiter: $(agent_log | tr '\n' ';')"
touch "${STATE_DIR}/release"; wait "${_live}" 2>/dev/null
# The stale pid is above the kernel ceiling (PID_MAX_LIMIT is 4194304 on 64-bit), so no
# process can hold it: 999999 was a live pid on a host whose pid_max is 4194304.
fresh_cold a11d; echo 3 > "${STATE_DIR}/status"; mkdir -p "${R}/run"; echo 4194305 > "${R}/run/hugmesh-tor-export-wait.pid"
HUGMESH_TOR_EXPORT_WAIT_TRIES=3 run_boot
has "$(agent_log)" "export waiter pid" && ok "A11c a STALE pidfile (dead pid) does not block a new waiter" || bad "A11c stale pidfile blocked the waiter: $(agent_log | tr '\n' ';')"
for _i in $(seq 1 300); do [ -e "${R}/run/hugmesh-tor-export-wait.pid" ] || break; /bin/sleep 0.1; done

# A12 — BOOT ONESHOT, OpenRC says crashed: no nested restart either.
fresh_root a12; echo 32 > "${STATE_DIR}/status"; run_boot
[ "$(rc_log)" = "tor status" ] && ok "A12 boot oneshot + crashed tor -> no nested restart/start (the cron restarts it)" \
    || bad "A12 boot oneshot touched a crashed tor: $(rc_log | tr '\n' ';')"

# A13 — BOOT ONESHOT, tor already running (a by-hand restart of the oneshot) and the
# torrc changed: reload exactly once, as on the cron path.
fresh_root a13; echo 0 > "${STATE_DIR}/status"; run_boot
[ "$(rc_log | grep -c -F 'tor reload')" -eq 1 ] && hasnt "$(rc_log)" "tor start" && hasnt "$(rc_log)" "restart" \
    && ok "A13 boot oneshot + running tor + changed torrc -> exactly one reload, no start/restart" || bad "A13: $(rc_log | tr '\n' ';')"

# A14 — BOOT ONESHOT on a REBOOT (key already minted, tor stopped): exported at once.
fresh_root a14; echo 3 > "${STATE_DIR}/status"; run_boot
[ "$(cat "${R}/var/lib/hugmesh/tor/hostname" 2>/dev/null)" = "${ONION_A}" ] && hasnt "$(rc_log)" "tor start" \
    && ok "A14 boot oneshot on a reboot exports the persisted hostname without starting tor" || bad "A14 reboot export: $(rc_log | tr '\n' ';')"

# A15 — CRON path (the @reboot run), cold first boot: tor stopped -> start it, then WAIT
# for the key tor mints mid-wait, and export it.
fresh_cold a15; echo 3 > "${STATE_DIR}/status"
echo 1 > "${STATE_DIR}/mint-at"; echo "${R}/var/lib/tor/hugmesh-onion/hostname" > "${STATE_DIR}/mint-file"
run_agent
has "$(rc_log)" "tor start" && ok "A15 cron path + stopped tor -> rc-service tor start" || bad "A15 cron path did not start a stopped tor: $(rc_log | tr '\n' ';')"
[ -s "${STATE_DIR}/sleep.log" ] && ok "A15 cron path waits for a key that is not minted yet" || bad "A15 no hostname wait on a cold boot"
[ "$(cat "${R}/var/lib/hugmesh/tor/hostname" 2>/dev/null)" = "${ONION_LATE}" ] \
    && ok "A15 the key minted during the wait is exported (first-boot export)" || bad "A15 first-boot hostname not exported after the wait"

# A16 — CRON path, the key never appears: bounded wait (WAIT_TRIES=2), logged, no export.
fresh_cold a16; echo 0 > "${STATE_DIR}/status"; run_agent
[ "$(grep -c . "${STATE_DIR}/sleep.log" 2>/dev/null)" = 2 ] && ok "A16 the wait is bounded by HUGMESH_TOR_WAIT_TRIES (2 sleeps)" \
    || bad "A16 slept $(grep -c . "${STATE_DIR}/sleep.log" 2>/dev/null) time(s), want 2"
has "$(agent_log)" "primary onion hostname not yet present" && [ ! -e "${R}/var/lib/hugmesh/tor/hostname" ] \
    && ok "A16 a never-minted key is logged 'not yet present' and nothing is exported" || bad "A16 missing-key path wrong"

# ── the OpenRC / cron wiring the boot sequence depends on (static) ──
INITD="${REPO}/specs/etc/init.d/hugmesh-tor-reconcile"
CRON="${REPO}/specs/etc/cron.d/hugmesh-tor-reconcile"
dep_body="$(sed -n '/^depend() {/,/^}/p' "${INITD}" | grep -v -E '^[[:space:]]*#')"
printf '%s\n' "${dep_body}" | grep -E '^[[:space:]]*before[[:space:]]+(.*[[:space:]])?tor([[:space:]]|$)' >/dev/null \
    && ok "init.d: depend() orders the oneshot 'before tor' (the managed torrc exists when tor first reads it)" \
    || bad "init.d: depend() no longer says 'before tor'"
cron_code="$(grep -v -E '^[[:space:]]*(#|$)' "${CRON}")"
printf '%s\n' "${cron_code}" | grep -E '^@reboot[[:space:]]+root[[:space:]].*/usr/sbin/hugmesh-tor-reconcile' >/dev/null \
    && ok "cron.d: an @reboot entry runs the agent (exports the first-boot hostname the boot oneshot cannot)" \
    || bad "cron.d: no @reboot entry — a first-boot hostname would wait for the next midnight run"
printf '%s\n' "${cron_code}" | grep -E '^0 0 [*] [*] [*][[:space:]]+root[[:space:]]+/usr/sbin/hugmesh-tor-reconcile' >/dev/null \
    && ok "cron.d: the daily entry runs the agent" || bad "cron.d: the daily entry is gone"
printf '%s\n' "${cron_code}" | grep -F 'RC_SVCNAME' >/dev/null \
    && bad "cron.d: a cron entry sets RC_SVCNAME (it would never start a stopped tor)" || ok "cron.d: no cron entry poses as the boot oneshot"

# ═════════════════════════════ B. the builders ════════════════════════════════
echo "== B. builders: PLAN_TOR_ONION across roles, then the real gate code =="
plan() {  # BUILDER ARGS... -> prints the plan (stderr folded in; ANSI kept)
    local b
    b="$1"; shift
    ( cd "${REPO}" && "./${b}" "$@" --env test -w "${WORK}/wd" --print-plan ) 2>&1
}
plan_val() { printf '%s\n' "$1" | sed -n "s/^PLAN_$2=//p"; }
leg() {  # LABEL WANT BUILDER ARGS...
    local label want out got
    label="$1"; want="$2"; shift 2
    out="$(plan "$@")"
    got="$(plan_val "${out}" TOR_ONION)"
    if [ "${got}" = "${want}" ]; then ok "B ${label}: PLAN_TOR_ONION=${got}"
    else bad "B ${label}: PLAN_TOR_ONION='${got}', want '${want}'"; printf '%s\n' "${out}" | tail -5 | sed 's/^/      | /'; fi
    LEG_OUT="${out}"
}
leg "x86 backend --optional-services tor"   "${WANT_ON}" build-x86-host-stage4.sh --role backend --optional-services tor
leg "x86 pki --with-tor"                    "${WANT_ON}" build-x86-host-stage4.sh --role pki --with-tor
leg "x86 frontend (tor not selected)"       "off"        build-x86-host-stage4.sh --role frontend
leg "x86 backend --with-tor --exclude-services tor" "off" build-x86-host-stage4.sh --role backend --with-tor --exclude-services tor
for role in desktop laptop standalone-unaffiliated; do
    for sel in "--with-tor" "--optional-services tor"; do
        # shellcheck disable=SC2086
        leg "x86 CLIENT ${role} ${sel}" "off" build-x86-host-stage4.sh --role "${role}" ${sel}
        has "${LEG_OUT}" "tor selected on CLIENT role '${role}' — dropped" \
            && ok "B x86 CLIENT ${role} ${sel}: the drop is WARNED (the check runs after the role is known)" \
            || bad "B x86 CLIENT ${role} ${sel}: no drop warning — the client check is dead again"
    done
done
leg "x86 backend --standalone --with-tor" "off" build-x86-host-stage4.sh --role backend --standalone --with-tor
has "${LEG_OUT}" "tor selected on CLIENT role 'backend' — dropped" \
    && ok "B x86 backend --standalone --with-tor: the drop is WARNED (the check runs after the STANDALONE fold)" \
    || bad "B x86 backend --standalone --with-tor: dropped SILENTLY — the client check runs before the STANDALONE fold"
leg "rpi5 frontend --optional-services tor" "${WANT_ON}" build-rpi5-stage4.sh --role frontend --optional-services tor
leg "rpi5 pki (tor not selected)"           "off"        build-rpi5-stage4.sh --role pki
leg "rpi5 CLIENT desktop --optional-services tor" "off"  build-rpi5-stage4.sh --role desktop --optional-services tor
has "${LEG_OUT}" "tor selected on CLIENT role 'desktop' — dropped" && ok "B rpi5 CLIENT desktop: the drop is warned" || bad "B rpi5 CLIENT desktop: no drop warning"

# ── hugmesh-generator#615: the SAME dead-CLIENT-check shape, for the four cluster-only
# services whose refusals sat before the role case (edge-ai, character-studio,
# character-forge, edge-ai-tts). Per CLIENT role and per flag: the drop is WARNED, and
# the NODE role still keeps the slug (the refusal is not over-broad).
for role in desktop laptop standalone-unaffiliated; do
    for pair in "edge-ai:--with-edge-ai" "character-studio:--with-character-studio" \
                "character-forge:--with-character-forge" "edge-ai-tts:--with-edge-ai-tts"; do
        slug="${pair%%:*}"; flag="${pair#*:}"
        out="$(plan build-x86-host-stage4.sh --role "${role}" "${flag}")"
        has "${out}" "${slug} selected on CLIENT role '${role}' — dropped" \
            && ok "B615 x86 CLIENT ${role} ${flag}: the drop is WARNED" \
            || bad "B615 x86 CLIENT ${role} ${flag}: no drop warning — the client refusal is dead again"
    done
done
out="$(plan build-x86-host-stage4.sh --role backend --standalone --with-edge-ai --with-character-studio --with-character-forge --with-edge-ai-tts)"
for slug in edge-ai character-studio character-forge edge-ai-tts; do
    has "${out}" "${slug} selected on CLIENT role 'backend' — dropped" \
        && ok "B615 x86 backend --standalone --with-${slug}: the drop is WARNED (after the STANDALONE fold)" \
        || bad "B615 x86 backend --standalone --with-${slug}: dropped SILENTLY — the refusal runs before the STANDALONE fold"
done
out="$(plan build-x86-host-stage4.sh --role laptop --optional-services edge-ai-tts,character-forge)"
has "${out}" "edge-ai-tts selected on CLIENT role 'laptop' — dropped" && has "${out}" "character-forge selected on CLIENT role 'laptop' — dropped" \
    && ok "B615 x86 CLIENT laptop --optional-services: the drop is WARNED however the slug arrived" \
    || bad "B615 x86 CLIENT laptop --optional-services: not warned"
out="$(plan build-x86-host-stage4.sh --role backend --with-edge-ai --with-character-studio --with-character-forge --with-edge-ai-tts)"
hasnt "${out}" "on CLIENT role" && [ "$(plan_val "${out}" OPTIONAL_SERVICES)" = "akkoma tuwunel phpbb edge-ai character-studio character-forge edge-ai-tts" ] \
    && ok "B615 x86 NODE backend keeps all four (no CLIENT warning, plan lists them)" \
    || bad "B615 x86 NODE backend: a node role lost a cluster service or was warned as CLIENT"
# edge-ai-analysis is the fifth cluster-only slug: --with-edge-ai-analysis folds BOTH
# edge-ai and edge-ai-analysis, so on a CLIENT role it used to warn for edge-ai only
# and leave edge-ai-analysis selected, silently, for the gate's dependsOn guard.
for role in desktop laptop standalone-unaffiliated; do
    out="$(plan build-x86-host-stage4.sh --role "${role}" --with-edge-ai-analysis)"
    has "${out}" "edge-ai-analysis selected on CLIENT role '${role}' — dropped" \
        && has "${out}" "edge-ai selected on CLIENT role '${role}' — dropped" \
        && ok "B615 x86 CLIENT ${role} --with-edge-ai-analysis: BOTH folded slugs are WARNED" \
        || bad "B615 x86 CLIENT ${role} --with-edge-ai-analysis: edge-ai-analysis (or edge-ai) dropped silently"
done
out="$(plan build-x86-host-stage4.sh --role backend --standalone --with-edge-ai-analysis)"
has "${out}" "edge-ai-analysis selected on CLIENT role 'backend' — dropped" \
    && ok "B615 x86 backend --standalone --with-edge-ai-analysis: the drop is WARNED" \
    || bad "B615 x86 backend --standalone --with-edge-ai-analysis: dropped SILENTLY"
out="$(plan build-x86-host-stage4.sh --role backend --with-edge-ai-analysis)"
hasnt "${out}" "on CLIENT role" && [ "$(plan_val "${out}" OPTIONAL_SERVICES)" = "akkoma tuwunel phpbb edge-ai edge-ai-analysis" ] \
    && ok "B615 x86 NODE backend --with-edge-ai-analysis keeps edge-ai + edge-ai-analysis (no CLIENT warning)" \
    || bad "B615 x86 NODE backend --with-edge-ai-analysis: lost a slug or was warned as CLIENT"
out="$(plan build-x86-host-stage4.sh --role backend --with-assistant)"
[ "$(plan_val "${out}" OPTIONAL_SERVICES)" = "akkoma tuwunel phpbb edge-ai assistant" ] \
    && ok "x86 NODE backend --with-assistant brings edge-ai with it" \
    || bad "x86 NODE backend --with-assistant: $(plan_val "${out}" OPTIONAL_SERVICES)"
out="$(plan build-x86-host-stage4.sh --role laptop --with-assistant)"
has "${out}" "assistant selected on CLIENT role 'laptop' — dropped" \
    && ok "x86 CLIENT laptop --with-assistant: the drop is WARNED" \
    || bad "x86 CLIENT laptop --with-assistant: dropped SILENTLY"
# the refusal must run AFTER the role case and the STANDALONE fold
x86_cs_ln="$(grep -n -F 'for _cs_slug in edge-ai edge-ai-analysis character-studio character-forge edge-ai-tts assistant; do' "${X86}" | head -1 | cut -d: -f1)"
[ -n "${x86_cs_ln}" ] && [ "${x86_cs_ln}" -gt "$(grep -n -E '^if [$][{]STANDALONE[}]; then$' "${X86}" | head -1 | cut -d: -f1)" ] \
    && ok "B615 x86: the cluster-service CLIENT drop (line ${x86_cs_ln}) is after the STANDALONE fold" \
    || bad "B615 x86: cluster-service CLIENT drop at '${x86_cs_ln}' is not after the STANDALONE fold"

# ── the builders' own tor definitions, loaded as bash would read them ──
tor_defs() {  # BUILDER -> the three definition lines (arrays + predicate), column 0
    grep -E '^(TOR_NODE_PACKAGES=|TOR_NODE_SERVICES=|_tor_node_selected\(\) \{)' "$1"
}
# shellcheck source=/dev/null
source "${REPO}/scripts/_optional-services-lib.sh"
# The three #579 builders' runlevel blocks place the cron through this lib.
# shellcheck source=/dev/null
source "${TORLIB}"
info() { :; }; warn() { :; }; _rsp_info() { :; }
for B in "${X86}" "${RPI5}" "${OPI5}" "${OPI4}" "${JETSON}"; do
    bn="$(basename "${B}")"
    defs="$(tor_defs "${B}")"
    [ "$(printf '%s\n' "${defs}" | grep -c .)" -eq 3 ] && ok "B ${bn}: exactly one TOR_NODE_PACKAGES / TOR_NODE_SERVICES / _tor_node_selected definition" \
        || { bad "B ${bn}: tor definitions not found exactly once"; printf '%s\n' "${defs}" | sed 's/^/      | /'; }
    eval "${defs}"
    [ "${TOR_NODE_PACKAGES[*]}" = "${REG_PKGS}" ] && ok "B ${bn}: TOR_NODE_PACKAGES == registry nodePackages" || bad "B ${bn}: TOR_NODE_PACKAGES '${TOR_NODE_PACKAGES[*]}' != registry '${REG_PKGS}'"
    [ "${TOR_NODE_SERVICES[*]}" = "${REG_SVCS}" ] && ok "B ${bn}: TOR_NODE_SERVICES == registry nodeServices" || bad "B ${bn}: TOR_NODE_SERVICES '${TOR_NODE_SERVICES[*]}' != registry '${REG_SVCS}'"

    # the runlevel block, executed for real against a sandbox sysroot
    blk="$(sed -n '/^if _tor_node_selected; then$/,/^fi$/p' "${B}")"
    [ -n "${blk}" ] || bad "B ${bn}: runlevel block 'if _tor_node_selected; then … fi' not found"
    for case_ in "false tor" "true tor" "false akkoma"; do
        ROLE_CLIENT="${case_% *}"; OPTIONAL_SERVICES="${case_#* }"
        SYSROOT="${WORK}/sys-${bn}-${ROLE_CLIENT}-${OPTIONAL_SERVICES}"
        mkdir -p "${SYSROOT}/etc/hugmesh/registry"; : > "${SYSROOT}/etc/hugmesh/registry/cron-tor-reconcile"
        SVCS=(); DEFAULT_SVCS=()
        eval "${blk}"
        got="${SVCS[*]}${DEFAULT_SVCS[*]}"
        if [ "${ROLE_CLIENT}" = false ] && [ "${OPTIONAL_SERVICES}" = tor ]; then
            [ "${got}" = "${REG_SVCS}" ] && [ -f "${SYSROOT}/etc/cron.d/hugmesh-tor-reconcile" ] \
                && ok "B ${bn}: node + tor -> runlevel gets '${got}' + the 24h cron" || bad "B ${bn}: node + tor -> runlevel '${got}', cron $( [ -f "${SYSROOT}/etc/cron.d/hugmesh-tor-reconcile" ] && echo yes || echo no)"
        else
            [ -z "${got}" ] && [ ! -e "${SYSROOT}/etc/cron.d/hugmesh-tor-reconcile" ] \
                && ok "B ${bn}: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} -> nothing linked" || bad "B ${bn}: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} linked '${got}'"
        fi
    done

    # static: every tor gate goes through the ONE predicate (comment lines ignored)
    code="$(grep -v -E '^[[:space:]]*#' "${B}")"
    n_bare="$(printf '%s\n' "${code}" | grep -c -F '_opt_selected tor')"
    [ "${n_bare}" -eq 2 ] && ok "B ${bn}: bare '_opt_selected tor' only in the predicate + the CLIENT drop (no gate bypasses _tor_node_selected)" \
        || { bad "B ${bn}: '_opt_selected tor' appears ${n_bare}x in code (want 2)"; printf '%s\n' "${code}" | grep -n -F '_opt_selected tor' | sed 's/^/      | /'; }
    n_pkg="$(printf '%s\n' "${code}" | grep -E '(PKGS|STAGE4_PACKAGES)\+?=' | grep -c -F 'net-vpn/tor')"
    [ "${n_pkg}" -eq 0 ] && ok "B ${bn}: no package assignment names net-vpn/tor literally (only via TOR_NODE_PACKAGES)" \
        || { bad "B ${bn}: ${n_pkg} package assignment(s) add net-vpn/tor outside TOR_NODE_PACKAGES (bypasses the gate)"; printf '%s\n' "${code}" | grep -E '(PKGS|STAGE4_PACKAGES)\+?=' | grep -n -F 'net-vpn/tor' | sed 's/^/      | /'; }
    n_rl="$(printf '%s\n' "${code}" | grep -E 'SVCS\+=\(' | grep -c -E '(^|[^_])tor([^-_a-z]|$)|hugmesh-tor-reconcile')"
    [ "${n_rl}" -eq 0 ] && ok "B ${bn}: no SVCS+= names tor literally (only via TOR_NODE_SERVICES)" \
        || bad "B ${bn}: ${n_rl} SVCS+= line(s) name tor literally"
done
# the CLIENT drop must run AFTER the role case (the x86 check used to run before it and never fired)
x86_role_ln="$(grep -n -E '^    laptop\|chromebook\)' "${X86}" | head -1 | cut -d: -f1)"
x86_drop_ln="$(grep -n -F 'if ${ROLE_CLIENT} && _opt_selected tor; then' "${X86}" | head -1 | cut -d: -f1)"
x86_sa_ln="$(grep -n -E '^if [$][{]STANDALONE[}]; then$' "${X86}" | head -1 | cut -d: -f1)"
[ -n "${x86_role_ln}" ] && [ -n "${x86_drop_ln}" ] && [ -n "${x86_sa_ln}" ] && [ "${x86_drop_ln}" -gt "${x86_role_ln}" ] && [ "${x86_drop_ln}" -gt "${x86_sa_ln}" ] \
    && ok "B x86: the CLIENT drop (line ${x86_drop_ln}) runs after the role case (line ${x86_role_ln}) AND the STANDALONE fold (line ${x86_sa_ln})" \
    || bad "B x86: CLIENT drop at '${x86_drop_ln}' is not after the role case '${x86_role_ln}' and the STANDALONE fold '${x86_sa_ln}'"

# x86 PKGS gate: the real line, executed.
eval "$(tor_defs "${X86}")"
pk_line="$(grep -E '^_tor_node_selected && PKGS=' "${X86}")"
[ "$(printf '%s\n' "${pk_line}" | grep -c .)" -eq 1 ] && ok "B x86: exactly one PKGS gate line, guarded by _tor_node_selected" || bad "B x86: PKGS gate line not found exactly once"
for case_ in "false tor:${REG_PKGS}" "true tor:" "false akkoma:"; do
    sel="${case_%%:*}"; want="${case_#*:}"
    ROLE_CLIENT="${sel% *}"; OPTIONAL_SERVICES="${sel#* }"; PKGS=""
    eval "${pk_line}" || true
    got="$(printf '%s' "${PKGS}" | tr -s ' ' | sed 's/^ //')"
    [ "${got}" = "${want}" ] && ok "B x86 PKGS: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} -> '${got}'" \
        || bad "B x86 PKGS: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} -> '${got}', want '${want}'"
done

# rpi5 package resolver: the real function, executed.
eval "$(tor_defs "${RPI5}")"
eval "$(awk '/^resolve_stage4_packages\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "${RPI5}")"
if declare -F resolve_stage4_packages >/dev/null; then
    SPECS_DIR="${REPO}/specs-rpi5"; BOARD=rpi5; ENCRYPT_ROOT=false
    EXTRA_PACKAGES=""; PACKAGES_ADD=""; PACKAGES_DROP=""
    for case_ in "false tor:yes" "true tor:no" "false akkoma:no"; do
        sel="${case_%%:*}"; want="${case_#*:}"
        ROLE_CLIENT="${sel% *}"; OPTIONAL_SERVICES="${sel#* }"
        set_="$(resolve_stage4_packages quiet 2>/dev/null)"
        if printf '%s\n' "${set_}" | grep -x -F "${REG_PKGS}" >/dev/null; then got=yes; else got=no; fi
        [ "${got}" = "${want}" ] && ok "B rpi5 resolve_stage4_packages: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} -> ${REG_PKGS} ${got}" \
            || bad "B rpi5 resolve_stage4_packages: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} -> ${REG_PKGS} ${got}, want ${want}"
    done
else
    bad "B rpi5: resolve_stage4_packages() could not be extracted"
fi

# the agent's default upstream IS the registry's
agent_up="$(sed -n 's/^UPSTREAM="\([^"]*\)"$/\1/p' "${AGENT}")"
[ "${agent_up}" = "${REG_UP}" ] && ok "B agent default UPSTREAM (${agent_up}) == registry torHiddenServiceUpstream" \
    || bad "B agent default UPSTREAM '${agent_up}' != registry '${REG_UP}'"

# ═════════════════════════════ C. the Go-Live card ═════════════════════════════
echo "== C. go-live tor-onion card states what a node publishes =="
GL="${WORK}/gl"; mkdir -p "${GL}/exp" "${GL}/out1" "${GL}/out2"
echo "${ONION_A}" > "${GL}/exp/hostname"; echo "${ONION_G}" > "${GL}/exp/games.hostname"
GL_ONION_EXPORT_DIR="${GL}/exp" bash -c 'source "$1"; glp_emit tor-onion "$2"' _ "${GOLIVE}" "${GL}/out1" >/dev/null 2>&1 \
    || bad "C glp_emit tor-onion failed"
ins="$(cat "${GL}/out1/instructions.txt" 2>/dev/null)"
has "${ins}" "Tor Browser -> https://${ONION_A}/" && ok "C card opens https://<onion>/" || bad "C card does not open https://<onion>/"
hasnt "${ins}" "http://${ONION_A}" && ok "C card never offers http://<onion> (the node serves :443 only)" || bad "C card still offers http://<onion>"
has "${ins}" "the onion :443 (HTTPS)" && hasnt "${ins}" "onion :80" && ok "C card maps the onion :443, not :80" || bad "C card port claim wrong"
has "${ins}" "127.0.0.1:443 by default" && ok "C card names the real default upstream" || bad "C card default upstream wrong"
has "${ins}" "the pki node under release-state internal" && has "${ins}" "backend" && hasnt "${ins}" "the ingress binds there on the backend node" \
    && ok "C card says WHICH node the default upstream is right on (pki under internal, backend once public)" || bad "C card still ties the default upstream to the backend node alone"
has "${ins}" "INGRESS ADMISSION (hugmesh-generator#614)" && has "${ins}" "hugmesh-tor-ingress-admit status" && has "${ins}" "CONTROL-PLANE node" \
    && has "${ins}" "NOT the login page" && hasnt "${ins}" "reachable from any Tor Browser, immediately" && hasnt "${ins}" "until #614 lands" \
    && ok "C card states the Ingress admission (#614): who admits the onion, how to check it, and that a worker's onion gets the edge's 404" || bad "C card's Ingress-admission text is missing or still says #614 has not landed"
has "${ins}" "CERTIFICATE:" && has "${ins}" "no .onion name is on it" && ok "C card carries the certificate note" || bad "C card lacks the certificate note"
has "${ins}" "curl -skI https://${ONION_A}/" && ok "C VERIFY line uses https + -k" || bad "C VERIFY line wrong"
[ "$(cat "${GL}/out1/onion.txt" 2>/dev/null)" = "${ONION_A}" ] && ok "C onion.txt is the primary address alone (Studio's golive test reads it whole)" || bad "C onion.txt changed shape"
[ "$(cat "${GL}/out1/domain-onions.txt" 2>/dev/null)" = "games ${ONION_G}" ] && ok "C domain-onions.txt lists each Tor domain's onion" || bad "C domain-onions.txt wrong"
has "${ins}" "https://${ONION_G}/" && ok "C card lists the domain onion" || bad "C card omits the domain onion"
rm -f "${GL}/exp/games.hostname"
GL_ONION_EXPORT_DIR="${GL}/exp" bash -c 'source "$1"; glp_emit tor-onion "$2"' _ "${GOLIVE}" "${GL}/out2" >/dev/null 2>&1
[ ! -e "${GL}/out2/domain-onions.txt" ] && ok "C no domain-onions.txt when the node serves only the primary onion" || bad "C empty domain-onions.txt emitted"

# ═════════════════════ D. tests/qemu/assertions.sh tor block ═════════════════════
echo "== D. assert_tor_node_contract against fixture roots =="
EXT="${WORK}/tor-assert.sh"
{
    echo 'PASS=0; FAIL=0'
    echo 'ok()   { echo "  PASS  $*"; }'
    echo 'bad()  { echo "  FAIL  $*"; }'
    echo 'skip() { echo "  SKIP  $*"; }'
    sed -n '/^_rl_has() {/,/^}/p' "${ASSERTIONS}"
    sed -n '/^assert_tor_node_contract() {/,/^}/p' "${ASSERTIONS}"
} > "${EXT}"
grep -F 'assert_tor_node_contract() {' "${EXT}" >/dev/null || bad "D assert_tor_node_contract() not extractable from assertions.sh"
grep -E '^assert_tor_node_contract "" live$' "${ASSERTIONS}" >/dev/null \
    && ok "D assertions.sh CALLS assert_tor_node_contract \"\" live on the guest" || bad "D assertions.sh never calls the tor block live"
DSTUB="${WORK}/dstub"; mkdir -p "${DSTUB}"
printf '#!/bin/bash\nexit "$(cat "${TOR_STATUS_FILE}" 2>/dev/null || echo 0)"\n' > "${DSTUB}/rc-service"; chmod +x "${DSTUB}/rc-service"
# sleep: instant, counted (the hostname wait is bounded, and the count is the bound).
printf '#!/bin/bash\necho sleep >> "${DSLEEP_LOG}"\n' > "${DSTUB}/sleep"; chmod +x "${DSTUB}/sleep"
has_v() { printf '%s\n' "$1" | grep -F -- "$2" | grep -F -- "$3" >/dev/null; }   # OUT VERDICT MSG
fx() {  # NAME ROLE ARTEFACTS... -> fixture root in FX
    local a
    FX="${WORK}/fx-$1"; rm -rf "${FX}"; mkdir -p "${FX}/etc/hugmesh" "${FX}/etc/runlevels/default" "${FX}/etc/init.d"
    echo "$2" > "${FX}/etc/hugmesh/role"; shift 2
    for a in "$@"; do
        case "${a}" in
            package)   mkdir -p "${FX}/usr/bin"; : > "${FX}/usr/bin/tor" ;;
            initd)     : > "${FX}/etc/init.d/tor" ;;
            agent)     mkdir -p "${FX}/usr/sbin"; printf '#!/bin/sh\n' > "${FX}/usr/sbin/hugmesh-tor-reconcile"; chmod +x "${FX}/usr/sbin/hugmesh-tor-reconcile" ;;
            admit)     mkdir -p "${FX}/usr/sbin"; printf '#!/bin/sh\n' > "${FX}/usr/sbin/hugmesh-tor-ingress-admit"; chmod +x "${FX}/usr/sbin/hugmesh-tor-ingress-admit" ;;
            sync)      mkdir -p "${FX}/usr/sbin"; printf '#!/bin/sh\n' > "${FX}/usr/sbin/hugmesh-tor-export-sync"; chmod +x "${FX}/usr/sbin/hugmesh-tor-export-sync" ;;
            sync-noexec) mkdir -p "${FX}/usr/sbin"; printf '#!/bin/sh\n' > "${FX}/usr/sbin/hugmesh-tor-export-sync"; chmod 0644 "${FX}/usr/sbin/hugmesh-tor-export-sync" ;;
            tor-linked) ln -s /etc/init.d/tor "${FX}/etc/runlevels/default/tor" ;;
            reconcile-linked) ln -s /etc/init.d/hugmesh-tor-reconcile "${FX}/etc/runlevels/default/hugmesh-tor-reconcile" ;;
            cron)      mkdir -p "${FX}/etc/cron.d"; : > "${FX}/etc/cron.d/hugmesh-tor-reconcile" ;;
            proc1)     mkdir -p "${FX}/proc/101"; echo tor > "${FX}/proc/101/comm" ;;
            proc2)     mkdir -p "${FX}/proc/102"; echo tor > "${FX}/proc/102/comm" ;;
            procother) mkdir -p "${FX}/proc/103"; echo sshd > "${FX}/proc/103/comm" ;;
            torrc)     mkdir -p "${FX}/etc/tor"; printf 'User tor\nHiddenServicePort 443 127.0.0.1:443\n' > "${FX}/etc/tor/torrc" ;;
            hostname)  mkdir -p "${FX}/var/lib/hugmesh/tor"; echo "${ONION_A}" > "${FX}/var/lib/hugmesh/tor/hostname" ;;
            adminconf) mkdir -p "${FX}/etc/kubernetes"; : > "${FX}/etc/kubernetes/admin.conf" ;;
            admitted|notadmitted|unknown)  # an admit agent whose `status` answers like the real one
                mkdir -p "${FX}/usr/sbin"
                case "${a}" in
                    admitted)    _st="${ONION_A} admitted" ;;
                    notadmitted) _st="${ONION_A} NOT admitted" ;;
                    unknown)     _st="${ONION_A} unknown (no readable Application devops/hugmesh-gateway-fe from this node)" ;;
                esac
                printf '#!/bin/sh\n[ "$1" = status ] && [ -n "${HUGMESH_TOR_ROOT}" ] && echo "%s"\n' "${_st}" > "${FX}/usr/sbin/hugmesh-tor-ingress-admit"
                chmod +x "${FX}/usr/sbin/hugmesh-tor-ingress-admit" ;;
        esac
    done
}
run_fx() {  # [live] [status-rc]
    echo "${2:-0}" > "${WORK}/tor-status"
    DSLEEP_LOG="${WORK}/dsleep.log"; : > "${DSLEEP_LOG}"
    TOR_STATUS_FILE="${WORK}/tor-status" DSLEEP_LOG="${DSLEEP_LOG}" PATH="${DSTUB}:${PATH}" bash -c '
        set -u; source "$1/scripts/_roles-lib.sh"; source "$2"; assert_tor_node_contract "$3" "$4"' _ "${REPO}" "${EXT}" "${FX}" "${1:-}" 2>&1
}
FULL=(package initd agent admit sync tor-linked reconcile-linked cron)
LIVE_OK=("${FULL[@]}" proc1 procother torrc hostname)

fx none backend; o="$(run_fx)"
has_v "${o}" PASS "tor not selected" && hasnt "${o}" FAIL && ok "D cluster node, no tor artefacts -> PASS 'not selected'" || { bad "D none"; echo "${o}" | sed 's/^/      | /'; }
fx full pki "${FULL[@]}"; o="$(run_fx)"
hasnt "${o}" FAIL && has_v "${o}" SKIP "not a live guest" && ok "D cluster node, full contract (static) -> no FAIL, runtime SKIPped" || { bad "D full static"; echo "${o}" | sed 's/^/      | /'; }
for miss in package tor-linked reconcile-linked cron; do
    arts=(); for a in "${FULL[@]}"; do [ "${a}" = "${miss}" ] || arts+=("${a}"); done
    fx "miss-${miss}" frontend "${arts[@]}"; o="$(run_fx)"
    has_v "${o}" FAIL "${miss} is MISSING" && ok "D half-applied selection without ${miss} -> FAIL names it" || { bad "D missing ${miss} not caught"; echo "${o}" | sed 's/^/      | /'; }
done
fx no-initd backend package agent tor-linked reconcile-linked cron; o="$(run_fx)"
has_v "${o}" FAIL "cannot start" && ok "D linked tor with no /etc/init.d/tor -> FAIL" || { bad "D missing init.d/tor not caught"; echo "${o}" | sed 's/^/      | /'; }
fx cli-bad desktop tor-linked reconcile-linked; o="$(run_fx)"
has_v "${o}" FAIL "on a CLIENT image" && ok "D client image with tor linked -> FAIL" || { bad "D client tor not caught"; echo "${o}" | sed 's/^/      | /'; }
fx cli-cron laptop cron; o="$(run_fx)"
has_v "${o}" FAIL "on a CLIENT image" && ok "D client image with the tor cron -> FAIL" || { bad "D client cron not caught"; echo "${o}" | sed 's/^/      | /'; }
fx cli-pkg desktop package; o="$(run_fx)"
has_v "${o}" FAIL "on a CLIENT image" && ok "D client image carrying only /usr/bin/tor -> FAIL (#583 item 6's package half)" || { bad "D client package-only not caught"; echo "${o}" | sed 's/^/      | /'; }
for srole in standalone-thin standalone-thick standalone-unaffiliated; do
    fx "sa-bad-${srole}" "${srole}" tor-linked; o="$(run_fx)"
    has_v "${o}" FAIL "on a CLIENT image" && ok "D ${srole} with tor linked -> FAIL (graded as a client)" || { bad "D ${srole} tor not caught"; echo "${o}" | sed 's/^/      | /'; }
done
fx sa-ok standalone-unaffiliated; o="$(run_fx)"
has_v "${o}" PASS "no tor node artefact" && hasnt "${o}" FAIL && ok "D clean standalone-unaffiliated image -> PASS" || { bad "D clean standalone"; echo "${o}" | sed 's/^/      | /'; }
for crole in omnibus edge-ai backend-gpu generic; do
    fx "cl-${crole}" "${crole}" "${FULL[@]}"; o="$(run_fx)"
    hasnt "${o}" FAIL && hasnt "${o}" "unusable" && has_v "${o}" PASS "tor selected — cron present" \
        && ok "D ${crole} graded as a cluster node (full contract -> no FAIL)" || { bad "D ${crole} not graded as a cluster node"; echo "${o}" | sed 's/^/      | /'; }
done
fx no-agent backend package initd admit tor-linked reconcile-linked cron; o="$(run_fx)"
has_v "${o}" FAIL "cannot start" && ok "D linked reconcile with no executable agent binary -> FAIL" || { bad "D missing agent binary not caught"; echo "${o}" | sed 's/^/      | /'; }
fx no-admit pki package initd agent tor-linked reconcile-linked cron; o="$(run_fx)"
has_v "${o}" FAIL "no executable /usr/sbin/hugmesh-tor-ingress-admit" && ok "D tor selected with no ingress-admit agent -> FAIL (#614: the onion would stop at the edge's 404)" || { bad "D missing ingress-admit agent not caught"; echo "${o}" | sed 's/^/      | /'; }
fx full-admit omnibus "${FULL[@]}"; o="$(run_fx)"
has_v "${o}" PASS "hugmesh-tor-ingress-admit is baked" && ok "D full contract -> the ingress-admit agent PASSes by name" || { bad "D ingress-admit PASS line missing"; echo "${o}" | sed 's/^/      | /'; }
has_v "${o}" PASS "hugmesh-tor-export-sync is baked" && ok "D full contract -> the export-sync agent PASSes by name" || { bad "D export-sync PASS line missing"; echo "${o}" | sed 's/^/      | /'; }
fx no-sync backend package initd agent admit tor-linked reconcile-linked cron; o="$(run_fx)"
has_v "${o}" FAIL "no executable /usr/sbin/hugmesh-tor-export-sync" && ok "D tor selected with no export-sync agent -> FAIL (#752: nothing applies the signed export)" || { bad "D missing export-sync agent not caught"; echo "${o}" | sed 's/^/      | /'; }
fx sync-noexec frontend package initd agent admit sync-noexec tor-linked reconcile-linked cron; o="$(run_fx)"
has_v "${o}" FAIL "no executable /usr/sbin/hugmesh-tor-export-sync" && ok "D an export-sync agent that is not executable -> FAIL (cron runs it by path)" || { bad "D non-executable export-sync not caught"; echo "${o}" | sed 's/^/      | /'; }
# the role classes must cover EXACTLY the canonical vocabulary — a role that drifts out
# of the lists would SKIP (fail open), a stale one would grade nothing.
fn_body="$(sed -n '/^assert_tor_node_contract() {/,/^}/p' "${ASSERTIONS}")"
cls_roles="$(printf '%s\n' "${fn_body}" | grep -E '^[[:space:]]+[a-z|-]+[)] _class=(cluster|client) ;;' | sed -E 's/^[[:space:]]+//; s/[)].*//' | tr '|' '\n' | sort | tr '\n' ' ')"
canon="$(bash -c 'source "$1/scripts/_roles-lib.sh"; printf "%s\n" ${HUGMESH_ROLES_CANONICAL}' _ "${REPO}" | sort | tr '\n' ' ')"
[ -n "${canon}" ] && [ "${cls_roles}" = "${canon}" ] && ok "D the tor block's role classes cover exactly HUGMESH_ROLES_CANONICAL" \
    || bad "D the tor block's role classes '${cls_roles}' != canonical '${canon}'"
fx cli-ok desktop; o="$(run_fx)"
has_v "${o}" PASS "no tor node artefact" && hasnt "${o}" FAIL && ok "D clean client image -> PASS" || { bad "D clean client"; echo "${o}" | sed 's/^/      | /'; }
fx live-ok backend "${LIVE_OK[@]}"; o="$(run_fx live 0)"
hasnt "${o}" FAIL && has_v "${o}" PASS "exactly one tor daemon" && has_v "${o}" PASS "v3 onion hostname is exported" \
    && ok "D live: started, one daemon, torrc 443, v3 hostname -> no FAIL" || { bad "D live ok"; echo "${o}" | sed 's/^/      | /'; }
fx live-two backend "${LIVE_OK[@]}" proc2; o="$(run_fx live 0)"
has_v "${o}" FAIL "2 tor daemons are running" && ok "D live: two tor processes -> FAIL (two owners, two daemons)" || { bad "D two daemons not caught"; echo "${o}" | sed 's/^/      | /'; }
arts=(); for a in "${LIVE_OK[@]}"; do [ "${a}" = proc1 ] || arts+=("${a}"); done
fx live-zero backend "${arts[@]}"; o="$(run_fx live 0)"
has_v "${o}" FAIL "no tor daemon is running" && ok "D live: no tor process -> FAIL" || { bad "D zero daemons not caught"; echo "${o}" | sed 's/^/      | /'; }
fx live-stopped backend "${LIVE_OK[@]}"; o="$(run_fx live 3)"
has_v "${o}" FAIL "NOT started" && ok "D live: rc-service status non-zero -> FAIL" || { bad "D stopped service not caught"; echo "${o}" | sed 's/^/      | /'; }
fx live-torrc backend "${LIVE_OK[@]}"; printf 'HiddenServicePort 80 127.0.0.1:80\n' > "${FX}/etc/tor/torrc"; o="$(run_fx live 0)"
has_v "${o}" FAIL "no managed 'HiddenServicePort 443" && ok "D live: torrc without the 443 stanza -> FAIL" || { bad "D torrc not caught"; echo "${o}" | sed 's/^/      | /'; }
fx live-host backend "${LIVE_OK[@]}"; echo "not-an-onion" > "${FX}/var/lib/hugmesh/tor/hostname"; o="$(run_fx live 0)"
has_v "${o}" FAIL "holds no v3 onion" && ok "D live: garbage exported hostname -> FAIL" || { bad "D hostname not caught"; echo "${o}" | sed 's/^/      | /'; }
# The exported hostname is WAITED for, bounded: 30 polls x 2 s. Shorter than the old
# first export (the @reboot cron after sleep 90), so a product regression to the
# cron-only export stays a FAIL here; long enough for the oneshot's export waiter.
arts=(); for a in "${LIVE_OK[@]}"; do [ "${a}" = hostname ] || arts+=("${a}"); done
fx live-nohost backend "${arts[@]}"; o="$(run_fx live 0)"
n_sl="$(grep -c . "${WORK}/dsleep.log" 2>/dev/null)"
has_v "${o}" FAIL "holds no v3 onion" && has_v "${o}" FAIL "after a 60s wait" && [ "${n_sl}" -eq 30 ] \
    && ok "D live: no exported hostname -> waits 30 x 2 s (bounded), then FAIL names the wait and the export waiter" \
    || { bad "D live no-hostname wait: ${n_sl} sleep(s), want 30"; echo "${o}" | sed 's/^/      | /'; }
fx live-ok2 backend "${LIVE_OK[@]}"; o="$(run_fx live 0)"
[ "$(grep -c . "${WORK}/dsleep.log" 2>/dev/null)" -eq 0 ] && has_v "${o}" PASS "v3 onion hostname is exported" \
    && ok "D live: an exported hostname is graded at once (no wait)" || { bad "D live: waited $(grep -c . "${WORK}/dsleep.log") time(s) with the hostname present"; echo "${o}" | sed 's/^/      | /'; }
# #614: the live admission leg (only a control-plane node, which holds admin.conf, can admit)
has_v "$(fx live-worker backend "${LIVE_OK[@]}"; run_fx live 0)" SKIP "a worker cannot admit its onion" \
    && ok "D live: no admin.conf -> the admission leg SKIPs (never a PASS it did not measure)" || bad "D live worker admission not skipped"
fx live-admitted pki "${LIVE_OK[@]}" adminconf admitted; o="$(run_fx live 0)"
hasnt "${o}" FAIL && has_v "${o}" PASS "every exported onion is an fe-gateway Ingress host" && ok "D live: control plane + admitted -> PASS" || { bad "D live admitted"; echo "${o}" | sed 's/^/      | /'; }
fx live-notadmitted pki "${LIVE_OK[@]}" adminconf notadmitted; o="$(run_fx live 0)"
has_v "${o}" FAIL "is NOT an fe-gateway Ingress host" && ok "D live: control plane + NOT admitted -> FAIL (the 404 at the edge)" || { bad "D live not-admitted not caught"; echo "${o}" | sed 's/^/      | /'; }
fx live-unknown pki "${LIVE_OK[@]}" adminconf unknown; o="$(run_fx live 0)"
has_v "${o}" SKIP "admission unknown" && hasnt "${o}" "every exported onion is an fe-gateway Ingress host" && ok "D live: Application unreadable -> SKIP, not PASS" || { bad "D live unknown"; echo "${o}" | sed 's/^/      | /'; }

# ═══════════ E. the export half (#629): wiring + the shared validators (static) ═══════════
# The fetch/verify/apply/report BEHAVIOUR is driven in tests/scripts/test-tor-export-sync.sh;
# this section pins what makes it RUN on a node: the cron entry, both builders' bake lines
# (executed), and that the sync refuses exactly the values the reconcile ignores.
echo "== E. hugmesh-tor-export-sync wiring + shared validators =="
SYNC="${REPO}/specs/usr/sbin/hugmesh-tor-export-sync"
TVLIB="${REPO}/specs/usr/lib/hugmesh/tor-verify.sh"
[ -f "${SYNC}" ] && [ -f "${TVLIB}" ] && ok "E the sync agent and tor-verify.sh exist" || bad "E missing ${SYNC} or ${TVLIB}"
sline="$(printf '%s\n' "${cron_code}" | grep -aE '[[:space:]]root[[:space:]]+/usr/sbin/hugmesh-tor-export-sync([[:space:]]|$)' || true)"
[ "$(printf '%s' "${sline}" | grep -ac .)" -eq 1 ] && ok "E cron.d: exactly one entry runs the export sync as root" || bad "E cron.d: sync entries: '${sline}'"
[ "$(awk '{print $1" "$2" "$3" "$4" "$5}' <<<"${sline}")" = '* * * * *' ] \
    && ok "E cron.d: the export sync runs every minute (the egress-VPN 60 s convergence floor; 'within one cron cycle' in #629)" \
    || bad "E cron.d: sync cadence '$(awk '{print $1" "$2" "$3" "$4" "$5}' <<<"${sline}")' is not every minute"
printf '%s\n' "${sline}" | grep -F 'RC_SVCNAME' >/dev/null && bad "E cron.d: the sync entry sets RC_SVCNAME" || ok "E cron.d: the sync entry does not pose as the boot oneshot"
for B in "${X86}" "${RPI5}"; do
    bn="$(basename "${B}")"
    cps="$(grep -av -E '^[[:space:]]*#' "${B}" | grep -aE '^[[:space:]]*cp "\$\{SHARED_SPECS\}/(usr/sbin|usr/lib/hugmesh|etc/init.d|etc/cron.d)/(hugmesh-tor-|tor-verify)')"
    SB="${WORK}/bake-e-${bn}"; rm -rf "${SB}"; mkdir -p "${SB}/usr/sbin" "${SB}/usr/lib/hugmesh" "${SB}/etc/init.d" "${SB}/etc/hugmesh/registry"
    # Bake from a copy whose files are all 0644 (#752): cp keeps the source's mode, so with
    # the repo's 100755 git mode an executable result would prove nothing about the
    # builder's own chmod +x.
    SS="${WORK}/specs-e-${bn}"; rm -rf "${SS}"
    ( cd "${REPO}/specs" && find usr/sbin usr/lib/hugmesh etc/init.d etc/cron.d -maxdepth 1 -type f \( -name 'hugmesh-tor-*' -o -name 'tor-verify.sh' \) ) \
        | while IFS= read -r f; do mkdir -p "${SS}/$(dirname "${f}")"; cp "${REPO}/specs/${f}" "${SS}/${f}"; chmod 0644 "${SS}/${f}"; done
    ( SHARED_SPECS="${SS}"; SYSROOT="${SB}"; eval "${cps}" ) >/dev/null 2>&1
    if [ -x "${SB}/usr/sbin/hugmesh-tor-export-sync" ] && cmp -s "${SB}/usr/sbin/hugmesh-tor-export-sync" "${SYNC}" \
       && [ -f "${SB}/usr/lib/hugmesh/tor-verify.sh" ] && cmp -s "${SB}/usr/lib/hugmesh/tor-verify.sh" "${TVLIB}" \
       && [ -x "${SB}/usr/sbin/hugmesh-tor-reconcile" ]; then
        ok "E ${bn}: its tor bake lines, executed, put an executable sync agent + tor-verify.sh next to the reconcile"
    else
        bad "E ${bn}: executed tor bake lines did not bake /usr/sbin/hugmesh-tor-export-sync (+x) and /usr/lib/hugmesh/tor-verify.sh"; printf '%s\n' "${cps}" | sed 's/^/      | /'
    fi
    # tor-verify.sh sources registry-verify.sh: the bake must put both in the same dir
    grep -aE '^[[:space:]]*cp "\$\{SHARED_SPECS\}/usr/lib/hugmesh/registry-verify.sh"[[:space:]]+"\$\{SYSROOT\}/usr/lib/hugmesh/registry-verify.sh"' "${B}" >/dev/null \
        && ok "E ${bn}: registry-verify.sh is baked to the same /usr/lib/hugmesh (tor-verify.sh sources it)" || bad "E ${bn}: registry-verify.sh bake line not found"
done
# the sync refuses exactly what the reconcile ignores: one spelling of each validator
rec_up="$(grep -aE '^_UPSTREAM_RE=' "${AGENT}")"; syn_up="$(grep -aE '^_UPSTREAM_RE=' "${SYNC}")"
[ -n "${rec_up}" ] && [ "${rec_up}" = "${syn_up}" ] && ok "E _UPSTREAM_RE is byte-identical in the reconcile and the sync" || bad "E _UPSTREAM_RE differs: reconcile '${rec_up}' sync '${syn_up}'"
rec_slug="$(grep -aoE '\^\[a-z0-9\]\[a-z0-9-\]\{0,62\}\$' "${AGENT}" | head -1)"
syn_slug="$(sed -n 's/^_SLUG_RE=.\(.*\).$/\1/p' "${SYNC}")"
[ -n "${rec_slug}" ] && [ "${rec_slug}" = "${syn_slug}" ] && ok "E the slug pattern is the same in both agents (${syn_slug})" || bad "E slug pattern differs: reconcile '${rec_slug}' sync '${syn_slug}'"
[ "$(sed -n 's/^_ONION_RE=.\(.*\).$/\1/p' "${SYNC}")" = '^[a-z2-7]{56}\.onion$' ] && ok "E the sync reports only v3 onions (admin-bff's TorOnionRules spelling)" || bad "E _ONION_RE drifted"
# the sync writes the two files the reconcile reads, by the same paths
grep -aF 'UPSTREAM_FILE="/etc/hugmesh/tor/upstream"' "${AGENT}" >/dev/null && grep -aF 'UPSTREAM_FILE="${TOR_ETC}/upstream"' "${SYNC}" >/dev/null && grep -aF 'TOR_ETC="${R}/etc/hugmesh/tor"' "${SYNC}" >/dev/null \
    && grep -aF 'DOMAINS_FILE="/etc/hugmesh/tor/domains"' "${AGENT}" >/dev/null && grep -aF 'DOMAINS_FILE="${TOR_ETC}/domains"' "${SYNC}" >/dev/null \
    && ok "E both agents name /etc/hugmesh/tor/upstream and /etc/hugmesh/tor/domains" || bad "E the two agents disagree on the file paths"
grep -aF 'EXPORT_DIR="/var/lib/hugmesh/tor"' "${AGENT}" >/dev/null && grep -aF 'EXPORT_DIR="${R}/var/lib/hugmesh/tor"' "${SYNC}" >/dev/null \
    && ok "E the sync reports from the directory the reconcile exports to (/var/lib/hugmesh/tor)" || bad "E export dir disagreement"
grep -aF 'tor_canonical_bytes' "${TVLIB}" >/dev/null && grep -aF '"v1-tor\n"' "${TVLIB}" >/dev/null && grep -aF 'registry-verify.sh' "${TVLIB}" >/dev/null \
    && ok "E tor-verify.sh spells v1-tor and layers on registry-verify.sh (one crypto path for every consumer)" || bad "E tor-verify.sh shape"
grep -aE '[|][[:space:]]*grep[[:space:]]+-[a-zA-Z]*q' "${SYNC}" "${TVLIB}" "${REPO}/tests/scripts/test-tor-export-sync.sh" >/dev/null && bad "E a quiet grep fed by a pipe under pipefail (a found match can report failure)" || ok "E no quiet grep fed by a pipe in the sync, the lib or its suite"

# ═══════════ F. the three boards that gained the onion (#579) ═══════════
# Section B above already runs these three builders' definitions, runlevel blocks and
# static pins through the same loop as x86/rpi5. Here: their plans, the shared bake
# lib, their package resolvers, and one offline end-to-end sysroot graded by
# assert_tor_node_contract.
echo "== F. orangepi5 / orangepi4-lts / jetson node builders carry the onion (#579) =="
leg "orangepi5 backend --optional-services tor"   "${WANT_ON}" build-orangepi5-stage4.sh --board orange-pi-5-plus --role backend --ram-gb 8 --optional-services "akkoma tor"
leg "orangepi5 pki (tor not selected)"            "off"        build-orangepi5-stage4.sh --board orange-pi-5-plus --role pki --ram-gb 8
leg "orangepi4-lts frontend --optional-services tor" "${WANT_ON}" build-orangepi4-lts-stage4.sh --role frontend --ram-gb 4 --optional-services "akkoma tor"
for jr in edge-ai backend-gpu omnibus; do
    leg "jetson ${jr} --optional-services tor"    "${WANT_ON}" build-jetson-stage4.sh --role "${jr}" --optional-services "akkoma tor"
done
leg "jetson edge-ai (tor not selected)"           "off"        build-jetson-stage4.sh --role edge-ai
leg "jetson CLIENT desktop --optional-services tor" "off"      build-jetson-stage4.sh --role desktop --optional-services tor
has "${LEG_OUT}" "tor selected on CLIENT role 'desktop' — dropped" && ok "F jetson CLIENT desktop: the drop is warned" || bad "F jetson CLIENT desktop: no drop warning"
out="$(plan build-orangepi5-stage4.sh --board orange-pi-5-plus --role backend --ram-gb 8 --optional-services "akkoma egress-vpn")"
has "${out}" "optional service(s) egress-vpn need a host daemon" && ok "F orangepi5: egress-vpn is still refused (only tor left the host-daemon refusal)" || bad "F orangepi5: egress-vpn no longer refused"
nrl="$(grep -E '^NODE_ROLE_UNSUPPORTED_HOST_SLUGS=' "${REPO}/scripts/_node-role-lib.sh")"
nrl="${nrl#*=}"; nrl="${nrl//\"/}"
case " ${nrl} " in
    *" tor "*) bad "F _node-role-lib.sh still refuses tor" ;;
    *) [ -n "${nrl}" ] && ok "F _node-role-lib.sh: tor is no longer a refused host-daemon slug (${nrl})" || bad "F NODE_ROLE_UNSUPPORTED_HOST_SLUGS not found" ;;
esac

# the shared bake lib == the rpi5 builder's own tor bake (same files, same places)
rpi_dsts="$(grep -aE '^cp "\$\{SHARED_SPECS\}/[^"]*tor[^"]*"[[:space:]]+"\$\{SYSROOT\}' "${RPI5}" \
    | sed -E 's/^cp "\$\{SHARED_SPECS\}\/([^"]*)"[[:space:]]+"\$\{SYSROOT\}([^"]*)".*/\1 \2/' | sort)"
lib_dsts="$(printf '%s\n' "${TOR_NODE_BAKE_FILES}" | awk 'NF {print $1, $2}' | sort)"
[ -n "${rpi_dsts}" ] && [ "${rpi_dsts}" = "${lib_dsts}" ] \
    && ok "F _tor-node-bake-lib.sh bakes exactly the rpi5 builder's tor files to the same paths ($(printf '%s\n' "${lib_dsts}" | grep -c .) files)" \
    || { bad "F the bake lib's file list differs from the rpi5 builder's tor cp lines"; diff <(printf '%s\n' "${rpi_dsts}") <(printf '%s\n' "${lib_dsts}") | sed 's/^/      | /'; }
for B in "${OPI5}" "${OPI4}" "${JETSON}"; do
    bn="$(basename "${B}")"
    code="$(grep -v -E '^[[:space:]]*#' "${B}")"
    has "${code}" 'source "${SCRIPT_DIR}/scripts/_tor-node-bake-lib.sh"' && ok "F ${bn}: sources the tor bake lib" || bad "F ${bn}: does not source scripts/_tor-node-bake-lib.sh"
    n_bake="$(printf '%s\n' "${code}" | grep -c -F 'bake_tor_node_agent "${SYSROOT}" "${SHARED_SPECS}"')"
    [ "${n_bake}" -eq 1 ] && ok "F ${bn}: calls bake_tor_node_agent once" || bad "F ${bn}: bake_tor_node_agent called ${n_bake}x (want 1)"
done

# the package resolvers, executed: net-vpn/tor only on a tor-selected node role
SB_ROOT="${WORK}/resolve"; mkdir -p "${SB_ROOT}"
for B in "${JETSON}" "${OPI5}" "${OPI4}"; do
    bn="$(basename "${B}")"
    eval "$(tor_defs "${B}")"
    unset -f resolve_stage4_packages
    eval "$(awk '/^resolve_stage4_packages\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "${B}")"
    declare -F resolve_stage4_packages >/dev/null || { bad "F ${bn}: resolve_stage4_packages() could not be extracted"; continue; }
    for case_ in "false tor:yes" "true tor:no" "false akkoma:no"; do
        sel="${case_%%:*}"; want="${case_#*:}"
        ROLE_CLIENT="${sel% *}"; OPTIONAL_SERVICES="${sel#* }"
        set_="$(
            # The extracted resolver reads more builder globals (flavor flags) than the
            # tor gate needs; their unset value is the default image, so no -u here.
            set +u
            ROLE=backend; SCRIPT_DIR="${REPO}"; EXTRA_PACKAGES=""; PACKAGES_ADD=""; PACKAGES_DROP=""; ENCRYPT_ROOT=false
            if ${ROLE_CLIENT}; then NODE_ROLE=false; ROLE_K8S=none; DESKTOP=light; else NODE_ROLE=true; ROLE_K8S=worker; DESKTOP=none; fi
            EDGE_AI=false; FLAVOR=installer; OPI5_FLAVOR=installer; OPI4_FLAVOR=installer
            NODE_ROLE_HOST_PACKAGES_LIST="specs-rpi5/portage/packages-node-host.list"
            case "${bn}" in
                build-jetson-stage4.sh) SPECS_DIR="${REPO}/specs-jetson" ;;
                build-orangepi5-stage4.sh) SPECS_DIR="${REPO}/specs-orangepi5" ;;
                *) SPECS_DIR="${REPO}/specs-orangepi4-lts" ;;
            esac
            resolve_stage4_packages quiet 2>/dev/null
        )"
        if printf '%s\n' "${set_}" | grep -x -F "${REG_PKGS}" >/dev/null; then got=yes; else got=no; fi
        [ "${got}" = "${want}" ] && ok "F ${bn} resolve_stage4_packages: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} -> ${REG_PKGS} ${got}" \
            || bad "F ${bn} resolve_stage4_packages: ROLE_CLIENT=${ROLE_CLIENT} OPTIONAL_SERVICES=${OPTIONAL_SERVICES} -> ${REG_PKGS} ${got}, want ${want}"
    done
done

# one offline end to end per board: the lib's bake + the builder's runlevel block +
# what the package ships (/usr/bin/tor, /etc/init.d/tor), linked as the builder links
# DEFAULT_SVCS, then graded by the REAL assert_tor_node_contract.
for pair in "${OPI5}:backend" "${OPI4}:frontend" "${JETSON}:edge-ai"; do
    B="${pair%%:*}"; role="${pair#*:}"; bn="$(basename "${B}")"
    for sel in tor akkoma; do
        SYSROOT="${WORK}/e2e-${bn}-${sel}"; rm -rf "${SYSROOT}"; mkdir -p "${SYSROOT}/etc/hugmesh" "${SYSROOT}/etc/runlevels/default"
        echo "${role}" > "${SYSROOT}/etc/hugmesh/role"
        bake_tor_node_agent "${SYSROOT}" "${REPO}/specs" || bad "F ${bn}: bake_tor_node_agent failed"
        eval "$(tor_defs "${B}")"
        ROLE_CLIENT=false; OPTIONAL_SERVICES="${sel}"; DEFAULT_SVCS=()
        eval "$(sed -n '/^if _tor_node_selected; then$/,/^fi$/p' "${B}")"
        if _tor_node_selected; then
            mkdir -p "${SYSROOT}/usr/bin"; : > "${SYSROOT}/usr/bin/tor"; : > "${SYSROOT}/etc/init.d/tor"
        fi
        for svc in "${DEFAULT_SVCS[@]+"${DEFAULT_SVCS[@]}"}"; do ln -s "/etc/init.d/${svc}" "${SYSROOT}/etc/runlevels/default/${svc}"; done
        FX="${SYSROOT}"; o="$(run_fx)"
        if [ "${sel}" = tor ]; then
            hasnt "${o}" FAIL && has_v "${o}" PASS "hugmesh-tor-export-sync is baked" \
                && ok "F ${bn} ${role} + tor: the baked sysroot passes the whole node Tor contract" \
                || { bad "F ${bn} ${role} + tor: the node Tor contract FAILs"; printf '%s\n' "${o}" | grep FAIL | sed 's/^/      | /'; }
        else
            hasnt "${o}" FAIL && has_v "${o}" PASS "tor not selected" \
                && ok "F ${bn} ${role} without tor: graded 'not selected' (agents baked inert, nothing linked)" \
                || { bad "F ${bn} ${role} without tor: not graded 'not selected'"; printf '%s\n' "${o}" | sed 's/^/      | /'; }
        fi
    done
done

echo
echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
