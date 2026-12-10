#!/usr/bin/env bash
# test-mesh-menu.sh — offline logic test for the on-node mesh console (#1200, on-node half):
# specs/usr/sbin/hugmesh-mesh-menu with tailscale, headscale and ssh replaced by stubs and
# /etc/hugmesh by a throwaway directory. No root, no network, no tailnet.
#
# Asserts:
#   (a) `nodes` lists this node and every peer, with tailnet IPs, online state and tags;
#   (b) `nodes --json` is valid JSON with one object per node and the right fields;
#   (c) on a headscale node, registered nodes with no peer row are listed separately;
#   (d) `ssh NODE` uses Tailscale SSH when the peer runs it, plain ssh otherwise;
#   (e) a node is found by host name, MagicDNS name, short MagicDNS label or tailnet IP;
#   (f) an unknown name is refused (exit 2) and NOTHING is run;
#   (g) an offline node is refused with its last-seen time; this node is refused too;
#       an ambiguous name is refused, while the tailnet IP still connects;
#   (h) a node whose tailscale is not Running exits 3 and names the control server;
#   (i) `self` reads role, control server, transport and posture from /etc/hugmesh only;
#   (j) the menu is reachable with NO_TUI=1 and quits on q;
#   (k) both image builders install the script next to hugmesh-go-live-menu.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MENU="${REPO}/specs/usr/sbin/hugmesh-mesh-menu"
[ -r "${MENU}" ] || { echo "  FAIL missing: ${MENU}"; exit 1; }
. "$(dirname "${BASH_SOURCE[0]}")/../lib/guard-preflight.sh"
guard_require_tools bash awk sed grep mktemp jq

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}" 2>/dev/null' EXIT
BIN="${WORK}/bin"; mkdir -p "${BIN}"
ETC="${WORK}/etc"; mkdir -p "${ETC}"

# tailscale stub: `status --json` prints ${WORK}/ts.json; `ip -4` prints the self IP;
# `ssh ARGS` records them. headscale stub prints ${WORK}/hs.json when it exists.
cat > "${BIN}/tailscale" <<EOF
#!/bin/bash
case "\$1" in
  status) cat "${WORK}/ts.json" ;;
  ip)     echo 100.64.0.1 ;;
  ssh)    shift; echo "tailscale-ssh \$*" >> "${WORK}/ran" ;;
esac
EOF
cat > "${BIN}/headscale" <<EOF
#!/bin/bash
[ -f "${WORK}/hs.json" ] && cat "${WORK}/hs.json" || exit 1
EOF
cat > "${BIN}/fake-ssh" <<EOF
#!/bin/bash
echo "plain-ssh \$*" >> "${WORK}/ran"
EOF
chmod +x "${BIN}"/*

cat > "${WORK}/ts.json" <<'EOF'
{"BackendState":"Running","MagicDNSSuffix":"mesh.internal",
 "Self":{"HostName":"pki","DNSName":"pki.mesh.internal.","TailscaleIPs":["100.64.0.1","fd7a::1"],"OS":"linux","Online":true,"Tags":["tag:pki"],"sshHostKeys":["k"]},
 "Peer":{
  "nodekey:b":{"HostName":"worker-b","DNSName":"worker-b.mesh.internal.","TailscaleIPs":["100.64.0.3"],"OS":"linux","Online":true,"Tags":["tag:worker"],"sshHostKeys":["k"]},
  "nodekey:a":{"HostName":"worker-a","DNSName":"worker-a.mesh.internal.","TailscaleIPs":["100.64.0.2"],"OS":"linux","Online":true,"Tags":["tag:worker","tag:edge"]},
  "nodekey:c":{"HostName":"laptop","DNSName":"laptop.mesh.internal.","TailscaleIPs":["100.64.0.9"],"OS":"windows","Online":false,"LastSeen":"2026-12-01T10:20:30.123456Z"}
 }}
EOF

export MM_TAILSCALE="${BIN}/tailscale" MM_HEADSCALE="${BIN}/headscale-absent" MM_SSH="${BIN}/fake-ssh" MM_ETC="${ETC}" NO_TUI=1
run() { "${MENU}" "$@"; }

# (a)
out="$(run nodes 2>&1)"; rc=$?
if [ "${rc}" -eq 0 ] && grep -q '4 node(s), 3 online' <<<"${out}" \
   && grep -qE 'pki +100\.64\.0\.1 +self' <<<"${out}" && grep -qE 'worker-a +100\.64\.0\.2 +yes' <<<"${out}" \
   && grep -qE 'laptop +100\.64\.0\.9 +no +2026-12-01T10:20:30Z +windows' <<<"${out}" && grep -q 'worker,edge' <<<"${out}"; then
    ok "(a) nodes lists self and every peer with IP, online state, last seen and tags"
else bad "(a) nodes table wrong (rc=${rc}):"$'\n'"${out}"; fi
# peers are sorted by name
if [ "$(grep -nE '^(worker-a|worker-b|laptop) ' <<<"${out}" | cut -d: -f2 | cut -d' ' -f1 | tr '\n' ' ')" = "laptop worker-a worker-b " ]; then
    ok "(a) peers are listed in name order"; else bad "(a) peer order: $(grep -oE '^(worker-a|worker-b|laptop)' <<<"${out}" | tr '\n' ' ')"; fi

# (b)
js="$(run nodes --json 2>/dev/null)"
if [ "$(jq 'length' <<<"${js}" 2>/dev/null)" = 4 ] \
   && [ "$(jq -r '.[] | select(.name=="worker-a") | "\(.ip) \(.online) \(.tailscale_ssh) \(.dns)"' <<<"${js}")" = "100.64.0.2 yes false worker-a.mesh.internal" ] \
   && [ "$(jq -r '.[] | select(.name=="worker-b") | .tailscale_ssh' <<<"${js}")" = true ]; then
    ok "(b) nodes --json is one object per node with the right fields"
else bad "(b) json wrong: ${js}"; fi

# (c)
cat > "${WORK}/hs.json" <<'EOF'
[{"given_name":"worker-a","ip_addresses":["100.64.0.2"],"online":true},
 {"given_name":"old-node","ip_addresses":["100.64.0.7"],"online":false}]
EOF
out="$(MM_HEADSCALE="${BIN}/headscale" run nodes 2>&1)"
if grep -q "not visible as a peer" <<<"${out}" && grep -qE 'old-node +100\.64\.0\.7 +online=no' <<<"${out}" \
   && ! grep -A5 'not visible' <<<"${out}" | grep 'worker-a' >/dev/null; then
    ok "(c) headscale-registered nodes without a peer row are listed separately (and only those)"
else bad "(c) headscale extras wrong:"$'\n'"${out}"; fi
rm -f "${WORK}/hs.json"

# (d) + (e)
rm -f "${WORK}/ran"
run ssh worker-b ops >/dev/null 2>&1; r1=$?
run ssh worker-a.mesh.internal ops >/dev/null 2>&1; r2=$?
run ssh worker-b >/dev/null 2>&1   # short name via host name, default user
USER=opsuser SUDO_USER= run ssh 100.64.0.2 >/dev/null 2>&1
ran="$(cat "${WORK}/ran" 2>/dev/null)"
expect=$'tailscale-ssh ops@100.64.0.3\nplain-ssh ops@100.64.0.2\ntailscale-ssh '"${SUDO_USER:-${USER:-admin}}"$'@100.64.0.3\nplain-ssh opsuser@100.64.0.2'
if [ "${r1}${r2}" = 00 ] && [ "${ran}" = "${expect}" ]; then
    ok "(d) Tailscale SSH for a peer that runs it, plain ssh otherwise; (e) host, MagicDNS and IP all resolve"
else bad "(d/e) ssh dispatch wrong (rc ${r1}${r2}):"$'\n'"${ran}"$'\n--- expected\n'"${expect}"; fi
rm -f "${WORK}/ran"
run ssh worker-a ops >/dev/null 2>&1   # short label "worker-a" from DNS and host name are the same row
[ "$(cat "${WORK}/ran" 2>/dev/null)" = "plain-ssh ops@100.64.0.2" ] && ok "(e) a name matching host and DNS label of one node is not ambiguous" \
  || bad "(e) single-node match wrong: $(cat "${WORK}/ran" 2>/dev/null)"

# (f)
rm -f "${WORK}/ran"
out="$(run ssh worker-z ops 2>&1)"; rc=$?
if [ "${rc}" -eq 2 ] && grep -q "no node named 'worker-z'" <<<"${out}" && [ ! -e "${WORK}/ran" ]; then
    ok "(f) an unknown node is refused with exit 2 and nothing runs"
else bad "(f) unknown node not refused (rc=${rc}, ran=$(cat "${WORK}/ran" 2>/dev/null))"; fi
out="$(run ssh 2>&1)"; [ $? -eq 2 ] && grep -q usage <<<"${out}" && ok "(f) ssh with no node prints usage, exit 2" || bad "(f) ssh usage: ${out}"

# (g)
out="$(run ssh laptop ops 2>&1)"; rc=$?
if [ "${rc}" -eq 2 ] && grep -q "offline; last seen 2026-12-01T10:20:30Z" <<<"${out}" && [ ! -e "${WORK}/ran" ]; then
    ok "(g) an offline node is refused with its last-seen time"
else bad "(g) offline node: rc=${rc} ${out}"; fi
out="$(run ssh pki ops 2>&1)"; rc=$?
[ "${rc}" -eq 2 ] && grep -q "is this node" <<<"${out}" && [ ! -e "${WORK}/ran" ] && ok "(g) connecting to this node itself is refused" \
  || bad "(g) self connect: rc=${rc} ${out}"

# (g2) two nodes with the same host name: the name is ambiguous and refused; the IP still works
jq '.Peer["nodekey:d"]={"HostName":"worker-a","DNSName":"worker-a-1.mesh.internal.","TailscaleIPs":["100.64.0.4"],"OS":"linux","Online":true}' \
    "${WORK}/ts.json" > "${WORK}/ts.dup"; cp "${WORK}/ts.json" "${WORK}/ts.orig"; cp "${WORK}/ts.dup" "${WORK}/ts.json"
rm -f "${WORK}/ran"
out="$(run ssh worker-a ops 2>&1)"; rc=$?
run ssh 100.64.0.4 ops >/dev/null 2>&1
cp "${WORK}/ts.orig" "${WORK}/ts.json"
if [ "${rc}" -eq 2 ] && grep -q "matches 2 nodes" <<<"${out}" && [ "$(cat "${WORK}/ran" 2>/dev/null)" = "plain-ssh ops@100.64.0.4" ]; then
    ok "(g) an ambiguous name is refused (exit 2); the tailnet IP still connects"
else bad "(g) ambiguous name: rc=${rc} ${out} ran=$(cat "${WORK}/ran" 2>/dev/null)"; fi
rm -f "${WORK}/ran"

# (h)
echo "https://hs.mesh.example" > "${ETC}/headscale-url"
jq '.BackendState="NeedsLogin"' "${WORK}/ts.json" > "${WORK}/ts2.json"; cp "${WORK}/ts.json" "${WORK}/ts.ok"; cp "${WORK}/ts2.json" "${WORK}/ts.json"
out="$(run nodes 2>&1)"; rc=$?
cp "${WORK}/ts.ok" "${WORK}/ts.json"
if [ "${rc}" -eq 3 ] && grep -q "NeedsLogin" <<<"${out}" && grep -q "https://hs.mesh.example" <<<"${out}"; then
    ok "(h) no tailnet connection exits 3 and names the state and the control server"
else bad "(h) not-running: rc=${rc} ${out}"; fi
out="$(MM_TAILSCALE="${BIN}/no-such-tailscale" run nodes 2>&1)"; rc=$?
[ "${rc}" -eq 3 ] && grep -q "not installed" <<<"${out}" && ok "(h) no tailscale at all exits 3 and says so" || bad "(h) no tailscale: rc=${rc} ${out}"

# (i)
echo pki > "${ETC}/role"; echo tor > "${ETC}/mesh-control-transport"
out="$(run self 2>&1)"
if grep -qE '^role +pki$' <<<"${out}" && grep -qE '^tailnet address +100\.64\.0\.1$' <<<"${out}" \
   && grep -qE '^control server +https://hs\.mesh\.example$' <<<"${out}" && grep -qE '^control path +tor$' <<<"${out}" \
   && grep -qE '^posture +internal$' <<<"${out}"; then
    ok "(i) self reads role, address, control server, transport and posture"
else bad "(i) self wrong:"$'\n'"${out}"; fi
echo public > "${ETC}/release-state"; printf 'a.example cloudflare\n# note\n\nb.example duckdns\n' > "${ETC}/domain-go-live"
out="$(run self 2>&1)"
grep -qE '^posture +public \(live\)$' <<<"${out}" && grep -q 'go live when ready: 2 domain(s)' <<<"${out}" \
  && ok "(i) self shows the live posture and the go-live-when-ready domains" || bad "(i) self posture:"$'\n'"${out}"

# (j)
out="$(printf 'q\n' | run 2>&1)"; rc=$?
[ "${rc}" -eq 0 ] && grep -q "Show every node in the mesh" <<<"${out}" && grep -q "Connect to a node" <<<"${out}" \
  && ok "(j) the menu renders without a TTY (NO_TUI=1) and quits on q" || bad "(j) menu: rc=${rc} ${out}"
out="$(printf '1\n\nq\n' | run 2>&1)"
grep -q '4 node(s), 3 online' <<<"${out}" && ok "(j) menu entry 1 shows the nodes" || bad "(j) menu nodes:"$'\n'"${out}"
out="$(run bogus 2>&1)"; [ $? -eq 2 ] && ok "(j) an unknown verb exits 2" || bad "(j) unknown verb: ${out}"

# (k)
for b in build-rpi5-stage4.sh build-x86-host-stage4.sh; do
    if grep -q 'usr/sbin/hugmesh-mesh-menu"' "${REPO}/${b}" && grep -qE 'chmod \+x "\$\{SYSROOT\}/usr/sbin/hugmesh-mesh-menu"' "${REPO}/${b}"; then
        ok "(k) ${b} installs hugmesh-mesh-menu"
    else bad "(k) ${b} does not install hugmesh-mesh-menu"; fi
done

echo "test-mesh-menu: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
