#!/usr/bin/env bash
# test-network-report.sh — the node half of the admin Network page's Local view
# (hugmesh-generator#1575, phase 2), offline: specs/usr/sbin/hugmesh-network-report driven
# against a sandbox node root, a FAKE sysfs (/sys/class/net), a fake /proc/net/route, and
# ping / ip / curl / getent / hugmesh-node-report-token STUBBED on PATH.
#
# WHAT IT PINS:
#   L. links: physical NICs are reported with operstate, addresses, speed and the four
#      counters; virtual ones (lo, veth*, cni*, flannel*, tailscale*, wg*) never; a bridge
#      only when it holds an address; a speed of -1 or an unreadable counter is null,
#      never 0; an interface name the BFF would refuse is skipped, not sent.
#   P. probes: the default gateway is decoded from /proc/net/route's little-endian hex;
#      the admin-bff host is resolved and probed as "server"; NETWORK_PROBE_TARGETS adds
#      at most 8 IP literals ("operator") and skips a name; a target is probed once; iputils
#      AND busybox summaries are both read; no answer is received=0 with no round trip.
#   R. the report: POSTed to <origin>/bff/internal/network/links, body shape, the bearer
#      token preferred over the internal token, the internal token sent from a header file
#      (never on the command line), a 422 / 401 / unreachable BFF logged and never fatal.
#   O. fail-soft: no node.env, no fingerprint, no BFF URL, no client cert, HUGMESH_NETWORK_REPORT=off.
#   K. one run at a time (flock) and the sweep of a dead run's scratch files.
#   W. wiring: every builder stages the agent and its cron, provision installs the cron,
#      and the suite is named in CI.
#
# WHAT IT CANNOT PROVE: a booted node's real sysfs, ping and SELinux domain, and a live
# admin-bff storing the report (live checks).
#
#   bash tests/scripts/test-network-report.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AGENT="${REPO}/specs/usr/sbin/hugmesh-network-report"
CRON="${REPO}/specs/etc/cron.d/hugmesh-network-report"
[ -f "${AGENT}" ] || { echo "FAIL missing ${AGENT}"; exit 1; }
for t in jq awk sed grep; do command -v "$t" >/dev/null || { echo "FAIL host lacks $t"; exit 1; }; done

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

FP='nodekey:abc+/DEF123=='

# ── sandbox builders ────────────────────────────────────────────────────────────────
# new_root DIR — a node root with node.env, client cert/key and an internal token.
new_root() {
    local r="$1"
    mkdir -p "${r}/etc/hugmesh/registry" "${r}/etc/hugmesh/pki" "${r}/var/lib/hugmesh"
    : > "${r}/etc/hugmesh/pki/node.crt"; : > "${r}/etc/hugmesh/pki/node.key"
    cat > "${r}/etc/hugmesh/registry/node.env" <<EOF
MACHINE_KEY_FP=${FP}
BFF_EXPORT_URL=https://admin-bff.mesh.example:8443/bff/admin/device-registry/export
BFF_CLIENT_CERT=${r}/etc/hugmesh/pki/node.crt
BFF_CLIENT_KEY=${r}/etc/hugmesh/pki/node.key
BFF_CA=${r}/etc/hugmesh/pki/ca.crt
BFF_INTERNAL_TOKEN_FILE=/etc/hugmesh/registry/internal-token
EOF
    printf 's3cret-token\n' > "${r}/etc/hugmesh/registry/internal-token"
}

# nic SYSFS NAME OPER SPEED RX TX RXE TXE [physical|bridge|virtual]
nic() {
    local d="$1/$2"
    mkdir -p "${d}/statistics"
    printf '%s\n' "$3" > "${d}/operstate"
    [ "$4" = "none" ] || printf '%s\n' "$4" > "${d}/speed"
    [ "$5" = "none" ] || printf '%s\n' "$5" > "${d}/statistics/rx_bytes"
    printf '%s\n' "$6" > "${d}/statistics/tx_bytes"
    printf '%s\n' "$7" > "${d}/statistics/rx_errors"
    printf '%s\n' "$8" > "${d}/statistics/tx_errors"
    case "${9:-physical}" in
        physical) mkdir -p "${d}/device" ;;
        bridge)   mkdir -p "${d}/bridge" ;;
    esac
}

# The stubs: curl records its args and the body; ping answers from ${STUB}/ping.<target>.
make_stubs() {
    local b="$1"
    mkdir -p "${b}"
    cat > "${b}/curl" <<'EOF'
#!/usr/bin/env bash
out=""; body=""; prev=""
for a in "$@"; do
    case "${prev}" in
        -o) out="${a}" ;;
        --data-binary) body="${a#@}" ;;
        -H) case "${a}" in @*) cp "${a#@}" "${STUB_DIR}/last-header" 2>/dev/null ;; esac ;;
    esac
    prev="${a}"
done
printf '%s\n' "$@" > "${STUB_DIR}/curl-args"
[ -n "${body}" ] && cp "${body}" "${STUB_DIR}/last-body"
code="$(cat "${STUB_DIR}/curl-code" 2>/dev/null || echo 200)"
[ -n "${out}" ] && cat "${STUB_DIR}/curl-resp" > "${out}" 2>/dev/null
[ "${code}" = "000" ] && { printf '000'; exit 7; }
printf '%s' "${code}"
EOF
    cat > "${b}/ping" <<'EOF'
#!/usr/bin/env bash
t="${!#}"
echo "${t}" >> "${STUB_DIR}/pinged"
if [ -f "${STUB_DIR}/ping.${t}" ]; then cat "${STUB_DIR}/ping.${t}"; exit 0; fi
printf '%s\n' "--- ${t} ping statistics ---" "3 packets transmitted, 0 received, 100% packet loss, time 2003ms"
exit 1
EOF
    cat > "${b}/ip" <<'EOF'
#!/usr/bin/env bash
# ip -o addr show dev <if> scope global
dev=""; prev=""
for a in "$@"; do [ "${prev}" = "dev" ] && dev="${a}"; prev="${a}"; done
[ -f "${STUB_DIR}/addr.${dev}" ] && cat "${STUB_DIR}/addr.${dev}"
exit 0
EOF
    cat > "${b}/getent" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "ahostsv4" ] && [ "$2" = "admin-bff.mesh.example" ] && echo "10.20.0.5      STREAM admin-bff.mesh.example"
exit 0
EOF
    cat > "${b}/hugmesh-node-report-token" <<'EOF'
#!/usr/bin/env bash
[ -f "${STUB_DIR}/bearer" ] && { cat "${STUB_DIR}/bearer"; exit 0; }
exit 1
EOF
    chmod +x "${b}"/*
}

# run_agent ROOT SYSFS ROUTE [env...] — runs the agent, prints its log.
run_agent() {
    local r="$1" s="$2" rt="$3"; shift 3
    env "$@" PATH="${STUB_DIR}:${PATH}" HUGMESH_NET_ROOT="${r}" HUGMESH_NET_SYSFS="${s}" HUGMESH_NET_ROUTE="${rt}" \
        bash "${AGENT}" 2>&1
}

STUB_DIR="${WORK}/stub"; export STUB_DIR
make_stubs "${STUB_DIR}"
printf '{"accepted":true,"stored":true}' > "${STUB_DIR}/curl-resp"

ROOT="${WORK}/root"; new_root "${ROOT}"
SYS="${WORK}/sys"; mkdir -p "${SYS}"
nic "${SYS}" eth0 up 1000 123456 654321 2 1
nic "${SYS}" wlan0 down -1 0 0 0 0
nic "${SYS}" br0 up none 999 888 0 0 bridge
nic "${SYS}" br1 up none 5 5 0 0 bridge          # no address: left out
nic "${SYS}" lo unknown none 1 1 0 0 virtual
nic "${SYS}" veth1a2b up 10000 1 1 0 0 virtual
nic "${SYS}" cni0 up none 1 1 0 0 bridge
nic "${SYS}" flannel.1 unknown none 1 1 0 0 virtual
nic "${SYS}" tailscale0 unknown none 1 1 0 0 virtual
nic "${SYS}" wg0 unknown none 1 1 0 0 virtual
nic "${SYS}" end1 weird none none 7 0 0           # bad operstate, unreadable rx
mkdir -p "${SYS}/bad name/device"                 # a name the BFF refuses
printf '    link/ether\n2: eth0    inet 192.168.1.20/24 brd 192.168.1.255 scope global eth0\\       valid_lft forever\n2: eth0    inet6 fd00::20/64 scope global \\       valid_lft forever\n' > "${STUB_DIR}/addr.eth0"
printf '5: br0    inet 10.0.0.9/24 scope global br0\n' > "${STUB_DIR}/addr.br0"
printf '6: cni0    inet 10.42.0.1/24 scope global cni0\n' > "${STUB_DIR}/addr.cni0"

ROUTE="${WORK}/route"
printf 'Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n' > "${ROUTE}"
printf 'eth0\t0001A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n' >> "${ROUTE}"
printf 'eth0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n' >> "${ROUTE}"

# iputils summary for the gateway, busybox summary for the server, 1 of 3 for one operator target.
printf '%s\n' "--- 192.168.1.1 ping statistics ---" "3 packets transmitted, 3 received, 0% packet loss, time 1003ms" \
    "rtt min/avg/max/mdev = 0.311/0.402/0.510/0.081 ms" > "${STUB_DIR}/ping.192.168.1.1"
printf '%s\n' "--- 10.20.0.5 ping statistics ---" "3 packets transmitted, 3 packets received, 0% packet loss" \
    "round-trip min/avg/max = 1.100/2.250/3.000 ms" > "${STUB_DIR}/ping.10.20.0.5"
printf '%s\n' "--- 10.0.0.2 ping statistics ---" "3 packets transmitted, 1 received, 66.6667% packet loss, time 2001ms" \
    "rtt min/avg/max/mdev = 4.000/4.000/4.000/0.000 ms" > "${STUB_DIR}/ping.10.0.0.2"
printf 'NETWORK_PROBE_TARGETS="10.0.0.2, 10.0.0.3 not-an-ip 192.168.1.1"\n' >> "${ROOT}/etc/hugmesh/registry/node.env"

echo "== L/P/R: one full report"
LOG="$(run_agent "${ROOT}" "${SYS}" "${ROUTE}")"
B="${STUB_DIR}/last-body"
check "a body was POSTed" "[ -s '${B}' ]"
check "to the origin's /bff/internal/network/links" "grep -qx 'https://admin-bff.mesh.example:8443/bff/internal/network/links' '${STUB_DIR}/curl-args'"
check "as a POST with JSON" "grep -qx 'POST' '${STUB_DIR}/curl-args' && grep -qx 'Content-Type: application/json' '${STUB_DIR}/curl-args'"
check "with the mTLS identity" "grep -qx -- '--cert' '${STUB_DIR}/curl-args' && grep -qx '${ROOT}/etc/hugmesh/pki/node.crt' '${STUB_DIR}/curl-args'"
check "fingerprint and checkedAt" "jq -e --arg fp '${FP}' '.machineKeyFp == \$fp and (.checkedAt | test(\"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\$\"))' '${B}' >/dev/null"
NAMES="$(jq -r '[.links[].name] | join(" ")' "${B}")"
check "links are the physical NICs and the addressed bridge, in sysfs order (got: ${NAMES})" "[ '${NAMES}' = 'br0 end1 eth0 wlan0' ]"
check "no virtual interface is reported" "! jq -e '.links[] | select(.name | test(\"^(lo|veth|cni|flannel|tailscale|wg)\"))' '${B}' >/dev/null"
check "a bridge without an address is left out" "! jq -e '.links[] | select(.name == \"br1\")' '${B}' >/dev/null"
check "a name the BFF would refuse is skipped" "! grep -q 'bad name' '${B}'"
check "eth0 carries operstate, speed and the four counters" "jq -e '.links[] | select(.name == \"eth0\") | .operState == \"up\" and .speedMbps == 1000 and .rxBytes == 123456 and .txBytes == 654321 and .rxErrors == 2 and .txErrors == 1' '${B}' >/dev/null"
check "eth0 carries both global addresses, CIDR form" "jq -e '.links[] | select(.name == \"eth0\") | .addresses == [\"192.168.1.20/24\", \"fd00::20/64\"]' '${B}' >/dev/null"
check "a speed of -1 is null, never 0" "jq -e '.links[] | select(.name == \"wlan0\") | .speedMbps == null and .operState == \"down\"' '${B}' >/dev/null"
check "an unknown operstate and an unreadable counter are null" "jq -e '.links[] | select(.name == \"end1\") | .operState == null and .rxBytes == null and .txBytes == 7' '${B}' >/dev/null"
check "the bridge holding the LAN address is reported" "jq -e '.links[] | select(.name == \"br0\") | .addresses == [\"10.0.0.9/24\"] and .speedMbps == null' '${B}' >/dev/null"
TARGETS="$(jq -r '[.probes[] | "\(.target)=\(.label)"] | join(" ")' "${B}")"
check "probes: gateway, server, then the operator IPs, each once (got: ${TARGETS})" "[ '${TARGETS}' = '192.168.1.1=gateway 10.20.0.5=server 10.0.0.2=operator 10.0.0.3=operator' ]"
check "the gateway is decoded from little-endian hex" "jq -e '.probes[0].target == \"192.168.1.1\"' '${B}' >/dev/null"
check "an iputils summary is read" "jq -e '.probes[0] | .sent == 3 and .received == 3 and .rttMs == 0.402' '${B}' >/dev/null"
check "a busybox summary is read" "jq -e '.probes[1] | .sent == 3 and .received == 3 and .rttMs == 2.25' '${B}' >/dev/null"
check "partial loss keeps the round trip" "jq -e '.probes[2] | .received == 1 and .rttMs == 4' '${B}' >/dev/null"
check "no answer is received 0 with no round trip" "jq -e '.probes[3] | .received == 0 and .rttMs == null' '${B}' >/dev/null"
check "a name in NETWORK_PROBE_TARGETS is skipped with a warning" "printf '%s' \"\${LOG}\" | grep \"'not-an-ip' is not an IP address\" >/dev/null"
check "the internal token goes in a header file" "grep -qx 'X-Internal-Token: s3cret-token' '${STUB_DIR}/last-header'"
check "the token is never on the command line" "! grep -q 's3cret-token' '${STUB_DIR}/curl-args'"
check "the scratch files are gone" "[ -z \"\$(ls -A '${ROOT}/var/lib/hugmesh/network-report' | grep -v '^.lock\$')\" ]"
check "the log says what was sent" "printf '%s' \"\${LOG}\" | grep 'reported 4 interface(s) and 4 probe(s)' >/dev/null"

echo "== P: at most 8 operator targets, 10 in all"
R2="${WORK}/root2"; new_root "${R2}"
printf 'NETWORK_PROBE_TARGETS=10.1.0.1 10.1.0.2 10.1.0.3 10.1.0.4 10.1.0.5 10.1.0.6 10.1.0.7 10.1.0.8 10.1.0.9\n' >> "${R2}/etc/hugmesh/registry/node.env"
LOG="$(run_agent "${R2}" "${SYS}" "${ROUTE}")"
check "ten probes at most" "[ \"\$(jq '.probes | length' '${STUB_DIR}/last-body')\" = 10 ]"
check "the ninth operator target is refused with a warning" "printf '%s' \"\${LOG}\" | grep \"more than 8 NETWORK_PROBE_TARGETS — '10.1.0.9'\" >/dev/null"

echo "== R: the bearer token wins"
printf 'bearer-xyz' > "${STUB_DIR}/bearer"
run_agent "${ROOT}" "${SYS}" "${ROUTE}" >/dev/null
check "Authorization: Bearer is sent" "grep -qx 'Authorization: Bearer bearer-xyz' '${STUB_DIR}/last-header'"
check "and no internal token alongside" "! grep -q 's3cret-token' '${STUB_DIR}/last-header'"
rm -f "${STUB_DIR}/bearer"

echo "== R: refusals are logged, never fatal"
for code in 422 401 000 500; do
    printf '%s' "${code}" > "${STUB_DIR}/curl-code"
    printf '{"error":"x"}' > "${STUB_DIR}/curl-resp"
    LOG="$(run_agent "${ROOT}" "${SYS}" "${ROUTE}")"; rc=$?
    check "HTTP ${code}: exit 0" "[ ${rc} -eq 0 ]"
    check "HTTP ${code}: a warning" "printf '%s' \"\${LOG}\" | grep 'WARNING: link report' >/dev/null"
done
printf '200' > "${STUB_DIR}/curl-code"
printf '{"accepted":true,"stored":false}' > "${STUB_DIR}/curl-resp"
LOG="$(run_agent "${ROOT}" "${SYS}" "${ROUTE}")"
check "an unregistered node is told so" "printf '%s' \"\${LOG}\" | grep 'not in the device registry yet' >/dev/null"
printf '{"accepted":true,"stored":true}' > "${STUB_DIR}/curl-resp"

echo "== O: fail-soft"
rm -f "${STUB_DIR}/last-body"
LOG="$(run_agent "${WORK}/nowhere" "${SYS}" "${ROUTE}")"; rc=$?
check "no node.env: exit 0, nothing sent" "[ ${rc} -eq 0 ] && [ ! -e '${STUB_DIR}/last-body' ]"
for k in MACHINE_KEY_FP BFF_EXPORT_URL BFF_CLIENT_CERT; do
    R3="${WORK}/r-${k}"; new_root "${R3}"
    sed -i "/^${k}=/d" "${R3}/etc/hugmesh/registry/node.env"
    LOG="$(run_agent "${R3}" "${SYS}" "${ROUTE}")"; rc=$?
    check "no ${k}: exit 0, nothing sent" "[ ${rc} -eq 0 ] && [ ! -e '${STUB_DIR}/last-body' ]"
done
LOG="$(run_agent "${ROOT}" "${SYS}" "${ROUTE}" HUGMESH_NETWORK_REPORT=off)"; rc=$?
check "HUGMESH_NETWORK_REPORT=off: exit 0, nothing sent" "[ ${rc} -eq 0 ] && [ ! -e '${STUB_DIR}/last-body' ]"
rm -f "${ROUTE}.none"; : > "${ROUTE}.none"
LOG="$(run_agent "${ROOT}" "${SYS}" "${ROUTE}.none")"
check "no default route: no gateway probe, the rest still sent" "jq -e '[.probes[].label] | index(\"gateway\") == null and length > 0' '${STUB_DIR}/last-body' >/dev/null"

echo "== K: one run at a time, stale scratch swept"
if command -v flock >/dev/null; then
    CD="${ROOT}/var/lib/hugmesh/network-report"
    : > "${CD}/report.ABCDEF.hdr"
    ( exec 9>"${CD}/.lock"; flock 9; sleep 3 ) & holder=$!
    sleep 0.5
    rm -f "${STUB_DIR}/last-body"
    LOG="$(run_agent "${ROOT}" "${SYS}" "${ROUTE}")"
    check "a second run skips while the first holds the lock" "printf '%s' \"\${LOG}\" | grep 'another report is still running' >/dev/null && [ ! -e '${STUB_DIR}/last-body' ]"
    wait "${holder}"
    run_agent "${ROOT}" "${SYS}" "${ROUTE}" >/dev/null
    check "the next run sweeps a dead run's header file" "[ ! -e '${CD}/report.ABCDEF.hdr' ]"
else
    echo "  SKIP flock absent"
fi

echo "== W: wiring"
check "the agent parses" "bash -n '${AGENT}'"
check "the cron runs the agent every minute as root" "grep -qE '^\* \* \* \* \* root /usr/sbin/hugmesh-network-report >> /var/log/hugmesh-network-report.log 2>&1\$' '${CRON}'"
for b in "${REPO}"/build-*-stage4.sh; do
    n="$(basename "${b}")"
    grep -q 'usr/sbin/hugmesh-device-registry-sync' "${b}" || continue
    check "${n} installs the agent" "grep -q 'SHARED_SPECS}/usr/sbin/hugmesh-network-report\" *\"\${SYSROOT}/usr/sbin/hugmesh-network-report\"' '${b}'"
    check "${n} stages the cron" "grep -q 'SHARED_SPECS}/etc/cron.d/hugmesh-network-report\" *\"\${SYSROOT}/etc/hugmesh/registry/cron-network-report\"' '${b}'"
done
check "provision installs the staged cron" "grep -q 'cron-network-report' '${REPO}/specs/etc/keys-provision/provision.sh' && grep -q '/etc/cron.d/hugmesh-network-report' '${REPO}/specs/etc/keys-provision/provision.sh'"
check "the suite runs in GitHub CI" "grep -q 'tests/scripts/test-network-report.sh' '${REPO}/.github/workflows/shell-suites.yml'"
check "the suite runs in GitLab CI" "grep -q 'tests/scripts/test-network-report.sh' '${REPO}/.gitlab-ci.yml'"

echo
echo "network-report: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
