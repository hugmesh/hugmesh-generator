#!/bin/bash
# keys-provision — first-boot provisioning from a USB "KEYS" partition.
#
# Installed to /usr/sbin/keys-provision and driven by the OpenRC
# "keys-provision" service. Runs on every boot but only does real work
# once (guarded by a state marker) unless the KEYS media carries a
# ".provision-force" file or KEYS_FORCE=1 is set in the environment.
#
# It looks for a removable device with a FAT32 filesystem labelled
# "KEYS" (override with KEYS_LABEL) and reads configuration, keys,
# passwords and certificates from it as plain files and JSON, then:
#
#   * generates SSH host keys (always, even with no KEYS media)
#   * creates users + sets passwords + installs authorized_keys
#   * sets hostname / timezone
#   * configures Wi-Fi / NetworkManager connections
#   * installs arbitrary certificates and files at given paths
#   * stages + optionally bootstraps headscale (control server)
#   * brings up the tailscale client against a login server
#   * stages Kubernetes PKI/config and optionally runs kubeadm
#   * runs any user-supplied post-provision scripts
#
# Expected layout on the KEYS partition (all parts optional):
#
#   KEYS/
#   ├── provision.json          top-level manifest (see keys-template/)
#   ├── users.json              user + root account definitions
#   ├── ssh/<user>.authorized_keys
#   ├── ssh/host/ssh_host_*_key[.pub]
#   ├── network/*.nmconnection
#   ├── headscale/config.yaml, *.key, acls.*, derp.yaml
#   ├── tailscale/authkey
#   ├── kubernetes/kubeadm-config.yaml, pki/*, join.json
#   ├── certs/*                 certificates referenced by files[]
#   └── secrets/*               anything referenced by files[] / run[]
#
# Nothing here is RPi-specific; the same engine runs under QEMU.

set -uo pipefail   # NOT -e: a failed step must not abort the whole run

# ── Configuration ──────────────────────────────────────────────────
LABEL="${KEYS_LABEL:-KEYS}"
MOUNT="${KEYS_MOUNT:-/run/keys}"
STATE_DIR="/var/lib/keys-provision"
LOG="/var/log/keys-provision.log"
DONE_MARKER="${STATE_DIR}/done"
USERS_MARKER="${STATE_DIR}/users.created"
# keys-users.created: written ONLY here, beside users.created, with "governed" or
# "ungoverned". users.created is ALSO touched by 01-firstboot for its own local account,
# so it cannot say "KEYS made the users"; 02-extra-local-users.start (the Studio's extra
# accounts) runs after the KEYS media is unmounted and reads this one to grant an extra
# administrator the way 01-firstboot grants --local-admin (sudoers.d on a KEYS image,
# nothing on a governed one).
KEYS_USERS_MARKER="${STATE_DIR}/keys-users.created"
FIND_RETRIES="${KEYS_FIND_RETRIES:-15}"   # USB enumeration can be slow

mkdir -p "${STATE_DIR}"
# kubeadm prints its join token and certificate key: the log is for root only.
( umask 077; : >> "${LOG}" ); chmod 0600 "${LOG}" 2>/dev/null || true
exec > >(tee -a "${LOG}") 2>&1

log()  { echo "[keys-provision $(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*"; }
warn() { log "WARNING: $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# ── Local-first mesh endpoint resolution ───────────────────────────
# A node provisioned before any public DNS exists must still be reachable by
# its LAN peers. So the mesh endpoint defaults to this node's primary LAN
# IPv4 and is only overridden by explicit config. Precedence (highest first):
#   1. provision.json .headscale.server_url
#   2. provision.json .mesh.endpoint
#   3. the baked brand var HEADSCALE_URL (written to /etc/hugmesh/headscale-url
#      at build time — env does not survive to first boot)
#   4. DEFAULT: http://<primary-LAN-IPv4>:8080
# This is the CONTROL node's own server_url. A WORKER resolves the control node
# with resolve_control_endpoint below, which puts the pki LAN address AHEAD of
# the baked HEADSCALE_URL until go-live; the two can therefore differ on a pki
# baked with a public HEADSCALE_URL (only the DERP host and OIDC callback follow
# server_url — registration and the netmap do not; docs/SECURITY.md).
#   4. DEFAULT: https://<primary-LAN-IPv4>:8080
# HTTPS by default (operator decision 2026-11-10, "Built-in relay on"): headscale's
# embedded DERP relay rides the server_url listener and tailscale clients only ever
# speak TLS to a DERP node, so a plain http:// default left peers with no direct
# path without a relay. headscale itself terminates TLS on its listener with a
# certificate from the mesh CA (provision_headscale_tls), and every node trusts that
# CA through provision_certs. An explicit http:// override is still honoured, and
# warned about. docs/HEADSCALE-DERP.md.
# Because peers also get MagicDNS (.mesh.magic_dns_domain) + the control node's
# stable hostname, a LAN-IP endpoint keeps working after a public domain is
# later published: the MagicDNS control-plane name is stable across the
# IP->domain transition; clients only re-pin if login_server itself changes.

# Primary outbound LAN IPv4 (RFC1918 only). Empty if none can be determined.
resolve_lan_ip() {
    local ip=""
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \([0-9.]*\).*/\1/p' | head -1)"
    [ -n "${ip}" ] || ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    case "${ip}" in
        10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) echo "${ip}" ;;
        *) [ -n "${ip}" ] && echo "${ip}" || true ;;  # last resort: any resolved IP
    esac
}

# ── Mesh control over Tor: a stable control name (OPT-IN, default lan) ─────────
# docs/MESH-CONTROL-OVER-TOR.md. provision.json .mesh.control_transport (written by
# gen-provision-keys.sh --mesh-control-transport; else the builder-baked
# /etc/hugmesh/mesh-control-transport; else lan):
#   lan        today's behaviour (the precedence above), nothing below runs;
#   lan+onion  every node dials https://<control_name>:<control port> (7443), and
#              /etc/hosts points that name at 127.77.0.1, where
#              hugmesh-mesh-control-relay listens. On a worker it passes each
#              connection to the pki's headscale on the LAN (<pki LAN address>:8080)
#              while that answers, else to the pki's dedicated control onion through
#              the local Tor client; on the pki it passes it to headscale itself
#              (127.0.0.1:8080). If this node cannot do that (no tor, no socat, no
#              valid name or onion) it falls back to lan, loudly;
#   onion      the same, always through the onion — and FAIL CLOSED: a node that
#              cannot run the Tor path dials nothing else (resolve_control_endpoint
#              returns no endpoint and provision_tailscale does not run `tailscale up`;
#              explicit .headscale.server_url / .mesh.endpoint / .tailscale.login_server
#              overrides are the operator's and still win).
# A PERMANENT fallback, not a handover: the name never changes, so no client ever
# needs `tailscale up --login-server --force-reauth`, and the DERP host (which follows
# server_url, host AND port) is the same name on every node. Before go-live the onion
# needs the internet (Tor never shortcuts over the LAN); an offline LAN still needs
# the LAN path.
#
# Why port 7443 and not headscale's own 8080: the relay must listen on the URL's port
# at 127.77.0.1, and a listener on one address cannot coexist with a WILDCARD listener
# on the same port. Workers carry wildcard :8080 listeners (lan-dns's CoreDNS health on
# ENV=test backend nodes), so the dial port is a dedicated one, and headscale keeps
# 8080 for the LAN, the firewall carve-out and `lan` (byte-identical).
#
# Why the default name is hs.<first label>-control.<rest>, NOT hs.<superdomain>:
# headscale 0.23.0 refuses to START when its server_url CONTAINS dns.base_domain (the
# MagicDNS domain, i.e. the superdomain) as a plain SUBSTRING — measured on the pinned
# image: base hugmesh.internal with https://hs.hugmesh.internal:8080 -> FTL "server_url
# cannot contain the base_domain"; base mesh.internal with the same URL -> FTL too
# (substring, not a label suffix); hs.hugmesh-control.internal -> serving. A name that
# overlaps is refused here and by gen-provision-keys.sh and the Studio.
MESH_CONTROL_LOOPBACK="127.77.0.1"
MESH_CONTROL_PORT_DEFAULT=7443
MESH_CONTROL_SERVICE_PORT=8080   # headscale's own TLS listener on the pki (the KEYS listen_addr)
MESH_CONTROL_TRANSPORT_BAKED="${MESH_CONTROL_TRANSPORT_BAKED:-/etc/hugmesh/mesh-control-transport}"

# lan | lan+onion | onion — malformed values fall back to lan, loudly (stderr).
resolve_mesh_control_transport() {
    local t; t="$(jqm '.mesh.control_transport // ""')"
    if [ -z "${t}" ] || [ "${t}" = "null" ]; then
        t="$(tr -d '[:space:]' < "${MESH_CONTROL_TRANSPORT_BAKED}" 2>/dev/null)"
    fi
    case "${t}" in
        ""|lan) echo lan ;;
        lan+onion|onion) echo "${t}" ;;
        *) warn "mesh control transport '${t}' is not lan, lan+onion or onion — using lan" >&2; echo lan ;;
    esac
}

# mesh_control_default_name <MagicDNS base domain> — hs.<first label>-control.<rest>
# (hugmesh.internal -> hs.hugmesh-control.internal): OUTSIDE the base domain. The same
# derivation as gen-provision-keys.sh and studio core/mesh_control.py (parity-tested).
mesh_control_default_name() {
    local sd="${1,,}"
    if [[ "${sd}" == *.* ]]; then echo "hs.${sd%%.*}-control.${sd#*.}"; else echo "hs.${sd}-control"; fi
}

# mesh_control_name_clash <name> <port> <base domain> — true when headscale 0.23.0
# would refuse to start with server_url https://<name>:<port> and that base_domain:
# it refuses when the URL CONTAINS the base domain as a substring (measured; see above).
mesh_control_name_clash() {
    [ -n "$3" ] && [[ "https://$1:$2" == *"$3"* ]]
}

# The control port (the URL's, the relay's and the onion's virtual port):
# .mesh.control_port, default 7443. Never headscale's own 8080 (the pki's forward
# 127.77.0.1:<port> -> 127.0.0.1:8080 would collide with headscale's wildcard bind).
resolve_mesh_control_port() {
    local p; p="$(jqm '.mesh.control_port // ""')"
    { [ -z "${p}" ] || [ "${p}" = "null" ]; } && p="${MESH_CONTROL_PORT_DEFAULT}"
    if [[ "${p}" =~ ^[0-9]{1,5}$ ]] && [ "$((10#${p}))" -ge 1 ] && [ "$((10#${p}))" -le 65535 ] \
       && [ "$((10#${p}))" -ne "${MESH_CONTROL_SERVICE_PORT}" ]; then
        echo "$((10#${p}))"
    else
        warn ".mesh.control_port '${p}' is not a port other than headscale's own ${MESH_CONTROL_SERVICE_PORT} — using ${MESH_CONTROL_PORT_DEFAULT}" >&2
        echo "${MESH_CONTROL_PORT_DEFAULT}"
    fi
}

# The stable control name (default: mesh_control_default_name of the MagicDNS base
# domain): a dotted DNS name, never an .onion, and never one headscale would refuse
# next to the MagicDNS base domain. Empty (with the reason on stderr) otherwise.
resolve_mesh_control_name() {
    local n dom; n="$(jqm '.mesh.control_name // ""')"
    dom="$(resolve_magic_dns_domain)"
    { [ -z "${n}" ] || [ "${n}" = "null" ]; } && n="$(mesh_control_default_name "${dom}")"
    n="${n,,}"
    if ! [[ "${n}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]] || [[ "${n}" == *.onion ]]; then
        warn "mesh control name '${n}' is not a dotted DNS name — mesh control over Tor cannot run on this node" >&2
        return 0
    fi
    if mesh_control_name_clash "${n}" "$(resolve_mesh_control_port 2>/dev/null)" "${dom}"; then
        warn "mesh control name '${n}' contains the MagicDNS domain '${dom}', and headscale refuses to start with such a server_url — mesh control over Tor cannot run on this node (re-make the sticks with a control name outside ${dom})" >&2
        return 0
    fi
    echo "${n}"
}

# The pki's control onion (56 base32 chars + .onion). Empty when absent or malformed.
resolve_mesh_control_onion() {
    local o; o="$(jqm '.mesh.control_onion // ""')"
    { [ -z "${o}" ] || [ "${o}" = "null" ]; } && return 0
    if [[ "${o}" =~ ^[a-z2-7]{56}\.onion$ ]]; then echo "${o}"
    else warn ".mesh.control_onion is not a v3 onion hostname — ignored" >&2; fi
}

# A short, loggable form of an onion address: the first 8 characters only. The
# address is not a secret, but every copy widens who can reach the control onion
# (docs/MESH-CONTROL-OVER-TOR.md "Who can reach the control onion").
mesh_control_onion_short() { printf '%s…' "${1:0:8}"; }

# True when this node runs the control plane over the stable name: a Tor transport,
# a valid name and onion, and the tools that carry it (tor, and socat for the
# node-local relay — on the pki too, where it forwards the control port to
# headscale). Anything missing: lan+onion falls back to lan, loudly; onion fails
# CLOSED (mesh_control_blocked).
mesh_control_active() {
    local t; t="$(resolve_mesh_control_transport)"
    [ "${t}" = lan ] && return 1
    [ -n "$(resolve_mesh_control_name)" ] || return 1
    local fallback="staying on lan"
    [ "${t}" = onion ] && fallback="Tor only: this node dials NO other control path"
    if [ -z "$(resolve_mesh_control_onion)" ]; then
        warn "mesh control transport ${t} but no .mesh.control_onion on this stick — ${fallback}" >&2
        return 1
    fi
    if ! have tor; then
        warn "mesh control transport ${t} but tor is not installed (build with --mesh-control-transport ${t}) — ${fallback}" >&2
        return 1
    fi
    if ! have socat; then
        warn "mesh control transport ${t} but socat is not installed (the node-local relay needs it) — ${fallback}" >&2
        return 1
    fi
    return 0
}

# True when the transport is `onion` (Tor only) but this node cannot run the Tor path:
# the node must then dial NOTHING (fail closed), never the LAN, the baked URL or the
# template's .nodes[] row.
mesh_control_blocked() {
    [ "$(resolve_mesh_control_transport 2>/dev/null)" = onion ] || return 1
    mesh_control_active 2>/dev/null && return 1
    return 0
}

mesh_control_url() { echo "https://$(resolve_mesh_control_name):$(resolve_mesh_control_port)"; }

# Resolve the mesh control-server endpoint (full URL, e.g. https://1.2.3.4:8080).
resolve_endpoint() {
    local ep=""
    ep="$(jqm '.headscale.server_url // ""')"
    if [ -z "${ep}" ] || [ "${ep}" = "null" ]; then ep="$(jqm '.mesh.endpoint // ""')"; fi
    # Mesh control over Tor (OPT-IN): the stable control name, ahead of the baked URL.
    if { [ -z "${ep}" ] || [ "${ep}" = "null" ]; } && mesh_control_active; then ep="$(mesh_control_url)"; fi
    if { [ -z "${ep}" ] || [ "${ep}" = "null" ]; } && mesh_control_blocked; then
        warn "mesh control transport onion (Tor only) but this control node cannot publish the control onion (see above) — Tor-only workers cannot reach it; headscale's server_url falls back to the node's own address" >&2
    fi
    if [ -z "${ep}" ] || [ "${ep}" = "null" ]; then
        [ -r /etc/hugmesh/headscale-url ] && ep="$(tr -d '[:space:]' < /etc/hugmesh/headscale-url 2>/dev/null)"
    fi
    if [ -z "${ep}" ] || [ "${ep}" = "null" ]; then
        # The address every other node was told (.mesh.pki_lan_ip), when this node holds it:
        # the one on the default route may be the router's, which can change at any time
        # and would leave the certificate and every login behind.
        local lan; lan="$(resolve_pki_lan_ip)"
        if [ -z "${lan}" ] || ! ip -4 -o addr show 2>/dev/null | grep -F " ${lan}/" >/dev/null; then
            lan="$(resolve_lan_ip)"
        fi
        [ -n "${lan}" ] && ep="https://${lan}:8080"
    fi
    [ "${ep}" = "null" ] && ep=""
    echo "${ep}"
}

# Is THIS node past go-live? The same predicate hugmesh-go-live and
# hugmesh-firewall-reconcile use: /etc/hugmesh/release-state reads "public" OR the
# /etc/hugmesh/go-live marker exists. An absent release-state file is internal.
# This is the NODE's own posture, not the mesh's: release-state is baked only into
# cluster-node images (bake_host_firewall — x86, rpi5 and the Orange Pi node roles;
# no desktop, appliance or Jetson image has the file) and says "internal" unless
# that image was built with --release-state public, and the marker reaches a node
# only once it is on the tailnet. A node this calls "not public" may still be
# joining a mesh that is live: control_endpoint_mesh_is_live below asks.
# The paths are test seams only.
node_is_public() {
    local rs_file="${HUGMESH_RELEASE_STATE_FILE:-/etc/hugmesh/release-state}"
    local marker="${HUGMESH_GO_LIVE_MARKER:-/etc/hugmesh/go-live}"
    [ -e "${marker}" ] && return 0
    [ -r "${rs_file}" ] && [ "$(tr -d '[:space:]' < "${rs_file}" 2>/dev/null)" = "public" ]
}

# ipv4_literal <value>: true for a dotted-quad IPv4 with every octet 0-255 and
# nothing else (no port, no whitespace, no newline). Everything that reaches a
# login URL or /etc/hosts from the manifest passes through a gate like this.
ipv4_literal() {
    local v="$1" o
    [[ "${v}" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
    local IFS=.
    for o in ${v}; do [ "$((10#${o}))" -le 255 ] || return 1; done
    return 0
}

# The pki node's LAN address as the OPERATOR confirmed it: provision.json
# .mesh.pki_lan_ip, stamped by gen-provision-keys.sh --pki-ip (the Studio requires
# it, with a static IP or a DHCP reservation behind it). Unlike .nodes[] — whose pki
# row is the template's hand-entered example (10.0.0.10) unless someone edited it —
# this key exists only when a real address was supplied. Empty when absent or not a
# plain IPv4 literal (a malformed value is dropped, never interpolated).
resolve_pki_lan_ip() {
    local ip; ip="$(jqm '.mesh.pki_lan_ip // ""')"
    { [ -z "${ip}" ] || [ "${ip}" = "null" ]; } && return 0
    if ipv4_literal "${ip}"; then
        echo "${ip}"
    else
        warn ".mesh.pki_lan_ip '${ip}' is not an IPv4 address — ignored" >&2
    fi
}

# ── Is the MESH live? Ask the network ──────────────────────────────
# node_is_public answers for this node from its own image, and a worker cannot
# learn from its image that the mesh went live after the image was built. So a
# worker provisioned AFTER go-live looked exactly like one provisioned before it,
# dialled the pki LAN address, and from outside that LAN never joined. What every
# image does have is the network: the mesh is live exactly when its baked control
# URL answers as a control server. The functions below ask that, with curl (in the
# stage3 every builder starts from, and requested by every platform's packages.list).

# The capability version this node's tailscale client sends with its first request
# to a control server (GET /key?v=<n>), so the question asked here is the one
# `tailscale up` will ask. 109 (tailscale 1.78.1) when the client cannot say.
# headscale answers /key with its Noise key for every v >= 39 (measured: 0.23.0).
control_probe_capver() {
    local v=""
    have tailscale && v="$(tailscale version --json 2>/dev/null | jq -r '.cap // empty' 2>/dev/null)"
    [[ "${v}" =~ ^[0-9]{1,6}$ ]] || v=109
    echo "${v}"
}

# control_server_answers <base-url> <seconds> — does <base-url> answer the way a
# control server answers a tailscale client's FIRST request? GET <base-url>/key?v=<n>
# must return a JSON body whose .publicKey is a Noise machine key ("mkey:" + 64 hex).
# https is verified against this node's trust store (never -k) and no redirect is
# followed. Everything else is "no": no route, no DNS, no answer in <seconds>, a TLS
# failure, an HTTP error, a captive portal's or a parked domain's page. The whole
# request, name lookup included, is bounded twice (curl --max-time, and `timeout`
# for a resolver that blocks inside libc); at most 64 KiB of answer is read.
# rc 0 = answers. rc 1 = does not; CONTROL_PROBE_WHY then says why, for the log.
control_server_answers() {
    local url="${1%/}" to="$2" body rc
    CONTROL_PROBE_WHY=""
    case "${url}" in
        http://*|https://*) ;;
        *) CONTROL_PROBE_WHY="it is not an http(s) URL"; return 1 ;;
    esac
    local cmd=(curl -sS -f --max-time "${to}" --connect-timeout "${to}" --proto '=http,https'
               --max-redirs 0 --max-filesize 65536 -H 'Accept: application/json'
               "${url}/key?v=$(control_probe_capver)")
    have timeout && cmd=(timeout -k 1 "$((to + 1))" "${cmd[@]}")
    body="$("${cmd[@]}" 2>/dev/null | head -c 65536; exit "${PIPESTATUS[0]}")"; rc=$?
    if [ "${rc}" -ne 0 ]; then
        case "${rc}" in
            6)          CONTROL_PROBE_WHY="its name does not resolve" ;;
            7)          CONTROL_PROBE_WHY="nothing accepts the connection" ;;
            28|124|137) CONTROL_PROBE_WHY="no answer within ${to}s" ;;
            22)         CONTROL_PROBE_WHY="it answers with an HTTP error" ;;
            35|51|58|60|77|83|90|91) CONTROL_PROBE_WHY="its TLS certificate does not verify on this node" ;;
            *)          CONTROL_PROBE_WHY="curl exit ${rc}" ;;
        esac
        return 1
    fi
    if printf '%s' "${body}" | jq -e '(.publicKey? // "") | type == "string" and test("^mkey:[0-9a-f]{64}$")' >/dev/null 2>&1; then
        return 0
    fi
    CONTROL_PROBE_WHY="it answers, but not as a control server (no Noise key at /key)"
    return 1
}

# How long control_endpoint_mesh_is_live keeps asking while NOTHING answers:
# provision.json .mesh.control_probe_wait, "<n>" or "<n>s", 0-600 seconds; 45 when
# absent or malformed. 0 = ask one round only.
control_probe_wait_seconds() {
    local w; w="$(jqm '.mesh.control_probe_wait // ""')"
    w="${w%s}"
    if [[ "${w}" =~ ^[0-9]{1,3}$ ]] && [ "${w}" -le 600 ]; then
        echo "${w}"
        return 0
    fi
    { [ -z "${w}" ] || [ "${w}" = "null" ]; } \
        || warn ".mesh.control_probe_wait '${w}' is not 0-600 seconds — using 45" >&2
    echo 45
}

# control_endpoint_mesh_is_live <pki-lan-url> — for a node that is NOT past go-live
# itself and holds a confirmed pki LAN address (resolve_control_endpoint step 3).
# rc 0: the baked HEADSCALE_URL answers as a control server, so the mesh is live and
#       the caller dials the baked URL, exactly as a node past go-live does.
# rc 1: keep the pki LAN address —
#   * the pki answers on the LAN and the baked URL does not: before go-live;
#   * neither answered within the wait: before go-live is the default (the public
#     name does not exist yet and the pki may still be booting — tailscaled keeps
#     dialling the address it is given);
#   * nothing is baked, or it IS the LAN URL, or there is no curl: nothing to ask.
# ORDER. The baked URL is asked first in every round and wins when both answer: it
# is the name the pki itself advertises, the one that still works when this node
# leaves the LAN, and — once the mesh is live — the pki LAN address is then never
# contacted at all (a worker on some other LAN does not offer its pre-auth key to
# whatever holds that RFC1918 address there).
# WAITING. keys-provision does its work once and tailscaled keeps the login server
# it is given, so one question asked before the uplink is up (a Wi-Fi profile this
# same run just installed, a NIC still waiting for DHCP) would pin the wrong answer
# for good. Both are therefore asked in rounds until one of them answers, for at
# most control_probe_wait_seconds. The usual first boot pays one round: a name that
# does not resolve fails at once, an unanswered one costs 4 s, then the pki answers.
control_endpoint_mesh_is_live() {
    local lan="${1%/}" baked="" budget round=0 deadline why_baked="" why_lan=""
    [ -r /etc/hugmesh/headscale-url ] && baked="$(tr -d '[:space:]' < /etc/hugmesh/headscale-url 2>/dev/null)"
    baked="${baked%/}"
    { [ -n "${baked}" ] && [ "${baked}" != "null" ] && [ "${baked}" != "${lan}" ]; } || return 1
    if ! have curl; then
        warn "control endpoint: no curl on this image, so the baked HEADSCALE_URL cannot be asked whether the mesh is live — keeping the pki LAN address ${lan} (before go-live)" >&2
        return 1
    fi
    budget="$(control_probe_wait_seconds)"
    deadline=$((SECONDS + budget))
    while :; do
        round=$((round + 1))
        if control_server_answers "${baked}" 4; then
            log "control endpoint: correction — the baked HEADSCALE_URL ${baked} answers as the control server, so the mesh is live: dialling it, not the pki LAN address ${lan}" >&2
            return 0
        fi
        why_baked="${CONTROL_PROBE_WHY}"
        if control_server_answers "${lan}" 3; then
            log "control endpoint: confirmed — the pki answers on the LAN (${lan}) and the baked HEADSCALE_URL ${baked} does not (${why_baked})" >&2
            return 1
        fi
        why_lan="${CONTROL_PROBE_WHY}"
        [ "${SECONDS}" -lt "${deadline}" ] || break
        [ "${round}" -eq 1 ] && log "control endpoint: neither the baked HEADSCALE_URL ${baked} (${why_baked}) nor the pki LAN address ${lan} (${why_lan}) answers yet — asking again for up to ${budget}s (this node's uplink or the pki may still be coming up)" >&2
        sleep 2
    done
    warn "control endpoint: neither the baked HEADSCALE_URL ${baked} (${why_baked}) nor the pki LAN address ${lan} (${why_lan}) answered in ${round} round(s) over ${budget}s — keeping the pki LAN address (before go-live is the default; tailscaled keeps dialling it). If this mesh is ALREADY live and this node is not on the pki's LAN, it will not join until it is provisioned again with its uplink working (.provision-force on the KEYS stick) or the stick names the server (.mesh.endpoint)" >&2
    return 1
}

# Control-node (pki) headscale endpoint as seen by a WORKER / additional CP.
# A non-control node has no local headscale, so its mesh login_server must point
# at the pki node, not at itself. Precedence (highest first):
#   1. provision.json .headscale.server_url   (explicit override)
#   2. provision.json .mesh.endpoint          (explicit override)
#   3. BEFORE GO-LIVE (node_is_public false): the confirmed pki LAN address,
#      http://<.mesh.pki_lan_ip>:8080. A worker's first boot happens before any
#      public name exists, so the baked public HEADSCALE_URL cannot answer yet; the
#      pki on the LAN can (the pki admits its headscale port from RFC1918 sources:
#      hugmesh-coturn-firewall, /etc/hugmesh/headscale-lan-control).
#   4. the baked brand HEADSCALE_URL (/etc/hugmesh/headscale-url)
#   5. the pki row of .nodes[] (http://<ip>:8080) — the template example unless
#      edited, so it stays BELOW the baked URL, as before.
# After go-live step 3 is skipped and the baked URL wins again — for a node that is
# past go-live itself (node_is_public), and for EVERY other node as soon as the
# baked URL answers as a control server (control_endpoint_mesh_is_live): a worker
# provisioned after go-live, on any image, on or off the pki's LAN, dials the baked
# URL as it did before step 3 existed. Step 3 holds only while the baked URL does
# not answer. Empty if none of these are known. Diagnostics go to stderr: stdout is
# the value. May wait (control_probe_wait_seconds) while nothing answers at all.
resolve_control_endpoint() {
    local ep=""
    ep="$(jqm '.headscale.server_url // ""')"
    if [ -z "${ep}" ] || [ "${ep}" = "null" ]; then ep="$(jqm '.mesh.endpoint // ""')"; fi
    # Mesh control over Tor (OPT-IN): the stable control name; the node-local relay
    # behind it prefers the pki on the LAN itself (provision_mesh_control).
    if { [ -z "${ep}" ] || [ "${ep}" = "null" ]; } && mesh_control_active; then
        ep="$(mesh_control_url)"
        log "control endpoint: mesh control over Tor — dialling the stable name ${ep} (node-local relay)" >&2
    fi
    # Tor only, and the Tor path cannot run here: FAIL CLOSED — no LAN address, no
    # baked URL, no .nodes[] row. provision_tailscale then does not run `tailscale up`.
    if { [ -z "${ep}" ] || [ "${ep}" = "null" ]; } && mesh_control_blocked; then
        warn "control endpoint: mesh control transport onion (Tor only), but the Tor path cannot run on this node (see above) — NO control endpoint: this node dials nothing until the image carries tor + socat and the stick a valid control name and onion" >&2
        echo ""
        return 0
    fi
    if [ -z "${ep}" ] || [ "${ep}" = "null" ]; then
        local lan_ip; lan_ip="$(resolve_pki_lan_ip)"
        if [ -n "${lan_ip}" ]; then
            if node_is_public; then
                log "control endpoint: this node is past go-live — the pki LAN address ${lan_ip} yields to the baked HEADSCALE_URL" >&2
            else
                ep="http://${lan_ip}:8080"
                log "control endpoint: before go-live — dialling the pki on the LAN (${ep}), not the baked HEADSCALE_URL" >&2
                # That was this node's own posture. The MESH may have gone live since
                # this image was built: when its baked URL answers, that URL (below).
                if control_endpoint_mesh_is_live "${ep}"; then ep=""; fi
            fi
        fi
    fi
    if [ -z "${ep}" ] || [ "${ep}" = "null" ]; then
        [ -r /etc/hugmesh/headscale-url ] && ep="$(tr -d '[:space:]' < /etc/hugmesh/headscale-url 2>/dev/null)"
    fi
    if [ -z "${ep}" ] || [ "${ep}" = "null" ]; then
        local pki_ip="" n i
        n="$(jqm '.nodes // [] | length')"
        for ((i = 0; i < n; i++)); do
            if [ "$(jqm ".nodes[$i].role")" = "pki" ]; then
                pki_ip="$(jqm ".nodes[$i].ip")"; break
            fi
        done
        if [ -n "${pki_ip}" ] && [ "${pki_ip}" != "null" ]; then
            if ipv4_literal "${pki_ip}"; then
                ep="http://${pki_ip}:8080"
            elif [[ "${pki_ip}" =~ ^[0-9A-Fa-f:]+$ && "${pki_ip}" == *:* ]]; then
                ep="http://[${pki_ip}]:8080"
            else
                warn "the pki row of .nodes[] has ip '${pki_ip}', not an IP address — not used as the control endpoint" >&2
            fi
        fi
    fi
    [ "${ep}" = "null" ] && ep=""
    echo "${ep}"
}

# Privileged Tailscale-SSH user. HARDENED DEFAULT: only ONE local user may open a
# Tailscale-SSH session into the node (root + others denied). For the PRIMARY
# core/cluster-node images that user is the SUPERADMIN; the admin-created
# mesh-extension flow (when built) provisions the building ADMIN instead — both
# arrive here as .tailscale.ssh_user. Precedence: explicit .tailscale.ssh_user
# else the first sudo user in users.json (the provisioned admin/superadmin) else
# "admin". Used to (a) scope the headscale SSH ACL (@@TS_SSH_USER@@) and (b) is
# implied by `tailscale up --ssh`.
# TODO(admin-mesh-extension): when the image_builder admin mesh-extension build
# path lands, set .tailscale.ssh_user to the building admin (domain-scoped) at
# that pipeline's gen-keys step; this resolver already honours it.
resolve_ssh_user() {
    local u f
    u="$(jqm '.tailscale.ssh_user // ""')"
    if [ -z "${u}" ] || [ "${u}" = "null" ]; then
        f="${BASE}/users.json"; [ -f "${f}" ] || f="${MANIFEST}"
        u="$(jq -r 'first((.users // [])[] | select(.sudo==true) | .name) // ""' "${f}" 2>/dev/null)"
    fi
    { [ -z "${u}" ] || [ "${u}" = "null" ]; } && u="admin"
    echo "${u}"
}

# MagicDNS base domain (overridable by .mesh.magic_dns_domain).
resolve_magic_dns_domain() {
    local d; d="$(jqm '.mesh.magic_dns_domain // ""')"
    { [ -z "${d}" ] || [ "${d}" = "null" ]; } && d="headnet.internal"
    echo "${d}"
}

# Stable, role-independent MagicDNS name for the k8s control plane
# (overridable by .mesh.cp_dns_name). Defaults to kube-api.<magic_dns_domain>.
resolve_cp_dns_name() {
    local n; n="$(jqm '.mesh.cp_dns_name // ""')"
    { [ -z "${n}" ] || [ "${n}" = "null" ]; } && n="kube-api.$(resolve_magic_dns_domain)"
    # Fail-closed: cp_dns_name is interpolated UNQUOTED-in-effect into headscale config.yaml
    # (dns.extra_records), /etc/hosts, and the kubeadm join API endpoint. Reject anything that
    # is not a plain dotted DNS name — this blocks embedded newlines / quotes / YAML-and-hosts
    # breakers that would inject an attacker A-record or host entry (mesh DNS poisoning /
    # control-plane MITM). Mirrors the magic_dns_domain (^[a-z0-9.-]+$) and ssh_user fail-closed
    # gates; on a malformed value fall back to the derived kube-api.<magic_dns_domain> default
    # (and the ultimate baked default if that too is malformed). warn -> stderr so it never
    # pollutes this resolver's command-substituted stdout.
    if [[ ! "${n}" =~ ^[a-z0-9.-]+$ ]]; then
        warn "cp_dns_name is not a valid dotted DNS name ([a-z0-9.-]) — using the derived default" >&2
        n="kube-api.$(resolve_magic_dns_domain)"
        [[ "${n}" =~ ^[a-z0-9.-]+$ ]] || n="kube-api.headnet.internal"
    fi
    echo "${n}"
}

# ── Always: ensure the SSH host key exists so sshd can start ───────
# ECDSA P-384, the one type hardened.conf serves (docs/CRYPTO-AUDIT.md). We do NOT use
# `ssh-keygen -A` (it also mints RSA and Ed25519, and ECDSA at P-256). provision_ssh_host_keys()
# may still install pre-generated keys from the KEYS partition; this is the fallback.
ensure_host_keys() {
    # An ECDSA key that is not P-384 (a prior ssh-keygen -A makes P-256) is replaced.
    if [ -f /etc/ssh/ssh_host_ecdsa_key ] \
            && [ "$(ssh-keygen -lf /etc/ssh/ssh_host_ecdsa_key 2>/dev/null | cut -d' ' -f1)" != 384 ]; then
        rm -f /etc/ssh/ssh_host_ecdsa_key /etc/ssh/ssh_host_ecdsa_key.pub
    fi
    if [ ! -f /etc/ssh/ssh_host_ecdsa_key ]; then
        log "Generating ECDSA P-384 SSH host key"
        ssh-keygen -t ecdsa -b 384 -N '' -f /etc/ssh/ssh_host_ecdsa_key </dev/null
    fi
    # Defence-in-depth: strip RSA/DSA host keys so a stale one can never be offered.
    for legacy in rsa dsa; do
        rm -f "/etc/ssh/ssh_host_${legacy}_key" "/etc/ssh/ssh_host_${legacy}_key.pub" 2>/dev/null || true
    done
}

# ── Locate + mount the KEYS partition ──────────────────────────────
BASE=""
find_and_mount() {
    # Testability / pre-mounted hook: if KEYS_PREMOUNTED=1 and the mount
    # already contains a manifest, use it directly (no block-device discovery).
    if [ "${KEYS_PREMOUNTED:-0}" = "1" ]; then
        if [ -f "${MOUNT}/provision.json" ] || [ -f "${MOUNT}/users.json" ]; then
            BASE="${MOUNT}"; log "Using pre-mounted KEYS data at ${BASE}"; return 0
        fi
        warn "KEYS_PREMOUNTED=1 but no manifest under ${MOUNT}"; return 1
    fi

    local dev="" tries=0
    while [ "${tries}" -lt "${FIND_RETRIES}" ]; do
        dev="$(blkid -L "${LABEL}" 2>/dev/null || true)"
        [ -n "${dev}" ] && break
        # Fallback: any vfat/exfat volume whose label matches
        dev="$(blkid -o device 2>/dev/null | while read -r d; do
                   lbl="$(blkid -s LABEL -o value "${d}" 2>/dev/null || true)"
                   [ "${lbl}" = "${LABEL}" ] && { echo "${d}"; break; }
               done)"
        [ -n "${dev}" ] && break
        tries=$((tries + 1))
        sleep 1
    done

    if [ -z "${dev}" ]; then
        warn "No partition labelled '${LABEL}' found after ${FIND_RETRIES}s."
        warn "Continuing without external provisioning data."
        return 1
    fi

    log "Found KEYS media: ${dev}"
    mkdir -p "${MOUNT}"
    modprobe vfat 2>/dev/null || true
    if ! mount -o ro,nosuid,nodev,noexec "${dev}" "${MOUNT}" 2>/dev/null; then
        # exFAT or a quirky FS — let the kernel autodetect
        mount -o ro "${dev}" "${MOUNT}" || { warn "Failed to mount ${dev}"; return 1; }
    fi

    # Support both KEYS/ at the root and a nested KEYS/keys/ directory
    if   [ -f "${MOUNT}/provision.json" ] || [ -f "${MOUNT}/users.json" ]; then
        BASE="${MOUNT}"
    elif [ -f "${MOUNT}/keys/provision.json" ] || [ -f "${MOUNT}/keys/users.json" ]; then
        BASE="${MOUNT}/keys"
    else
        BASE="${MOUNT}"
    fi
    log "Provisioning data root: ${BASE}"
    return 0
}

cleanup() { umount "${MOUNT}" 2>/dev/null || true; }

# ── JSON helpers (jq required; present in the image) ───────────────
MANIFEST=""
jqm()  { jq -r "$1" "${MANIFEST}" 2>/dev/null; }            # query manifest
jqe()  { jq -e "$1" "${MANIFEST}" >/dev/null 2>&1; }         # test existence
kf()   { printf '%s/%s\n' "${BASE}" "$1"; }                  # resolve KEYS path

# ── Users + root ───────────────────────────────────────────────────
# ── Desktop-governance detection (shared signal) ────────────────────────────
# Returns 0 (true) iff THIS image is desktop-governance-GOVERNED, i.e. it carries
# the desktop-governance config templates either baked into the image
# (/etc/hugmesh/desktop-governance) or supplied on the KEYS USB
# (KEYS/desktop-governance/). This is the SAME signal provision_desktop_governance()
# keys off to decide whether to render the SSO-claim sudo gate, so the two stay in
# lockstep. On a governed image, sudo MUST flow ONLY through the `desktop-sudo`
# group/polkit claim (revocable at the IdP) — so provision_users() suppresses the
# per-user static sudoers.d grant + the standing wheel-group sudo conferral, and
# provision_desktop_governance() installs the polkit gate. Non-governed images
# keep their existing behavior unchanged.
desktop_governance_governed() {
    [ -d /etc/hugmesh/desktop-governance ] && return 0
    [ -d "${BASE}/desktop-governance" ] && return 0
    return 1
}

# mark_keys_users — record that KEYS provisioning created accounts (see KEYS_USERS_MARKER).
mark_keys_users() {
    touch "${USERS_MARKER}"
    if desktop_governance_governed; then
        echo governed > "${KEYS_USERS_MARKER}"
    else
        echo ungoverned > "${KEYS_USERS_MARKER}"
    fi
}

provision_users() {
    local f="${BASE}/users.json"
    [ -f "${f}" ] || f="${MANIFEST}"          # users may live in provision.json
    [ -f "${f}" ] || { log "No users.json — skipping user creation"; return 0; }
    jq -e '.users' "${f}" >/dev/null 2>&1 || jq -e '.root' "${f}" >/dev/null 2>&1 || {
        log "No .users/.root in ${f}"; return 0; }

    local n i
    n="$(jq '(.users // []) | length' "${f}" 2>/dev/null || echo 0)"
    log "Creating ${n} user(s) from ${f}"

    for ((i = 0; i < n; i++)); do
        local name comment shell uid groups sudo nopw phash plain
        name="$(jq -r ".users[$i].name" "${f}")"
        [ -n "${name}" ] && [ "${name}" != "null" ] || { warn "user[$i] has no name"; continue; }
        # test_only: an account for automated testing. Only an image built with --env test
        # creates it; prod, or an image that does not say, refuses, whatever stick is plugged in.
        if [ "$(jq -r ".users[$i].test_only // false" "${f}")" != "false" ] \
           && [ "$(cat "${HUGMESH_ENV_FILE:-/etc/hugmesh/env}" 2>/dev/null)" != "test" ]; then
            warn "user ${name} is for test images only and this is not one: NOT created"
            continue
        fi
        comment="$(jq -r ".users[$i].comment // \"\"" "${f}")"
        shell="$(jq -r ".users[$i].shell // \"/bin/bash\"" "${f}")"
        uid="$(jq -r ".users[$i].uid // \"\"" "${f}")"
        groups="$(jq -r ".users[$i].groups // [\"wheel\",\"audio\",\"video\",\"usb\"] | join(\",\")" "${f}")"
        sudo="$(jq -r ".users[$i].sudo // false" "${f}")"
        nopw="$(jq -r ".users[$i].sudo_nopasswd // false" "${f}")"

        # On a desktop-governance-GOVERNED image, sudo is the SSO `desktop-sudo`
        # claim's job ONLY (revocable at the IdP). Strip the sudo-conferring
        # `wheel` group from this user's supplementary groups so no KEYS user
        # ever gets STANDING root via the base image's `%wheel ALL=(ALL) ALL`
        # line. Non-wheel groups (audio/video/usb/...) are preserved. polkit's
        # 49-hugmesh-desktop-sudo.rules is the sole escalation route.
        if desktop_governance_governed; then
            local _kept _gg; _kept=""
            IFS=',' read -ra _gg <<< "${groups}"
            for _g in "${_gg[@]}"; do
                [ -z "${_g}" ] && continue
                [ "${_g}" = "wheel" ] && continue
                _kept="${_kept:+${_kept},}${_g}"
            done
            [ "${groups}" != "${_kept}" ] && \
                log "desktop-governance: governed image — dropping sudo-conferring 'wheel' from ${name}'s groups (sudo via desktop-sudo SSO claim only)"
            groups="${_kept}"
        fi
        phash="$(jq -r ".users[$i].password_hash // \"\"" "${f}")"
        plain="$(jq -r ".users[$i].password // \"\"" "${f}")"

        # Ensure the requested supplementary groups exist before useradd.
        local _g; IFS=',' read -ra _grps <<< "${groups}"
        for _g in "${_grps[@]}"; do
            [ -z "${_g}" ] && continue
            getent group "${_g}" >/dev/null 2>&1 || groupadd "${_g}" 2>/dev/null || true
        done

        if id "${name}" >/dev/null 2>&1; then
            log "User ${name} already exists — updating"
        else
            local args=(-m -s "${shell}" -c "${comment}" -G "${groups}")
            [ -n "${uid}" ] && args+=(-u "${uid}")
            useradd "${args[@]}" "${name}" && log "Created user ${name}" \
                || warn "useradd ${name} failed"
        fi

        if [ -n "${phash}" ]; then
            printf '%s:%s\n' "${name}" "${phash}" | chpasswd -e \
                && log "Set password hash for ${name}"
        elif [ -n "${plain}" ]; then
            printf '%s:%s\n' "${name}" "${plain}" | chpasswd \
                && log "Set (plaintext-sourced) password for ${name}"
        fi

        install_authorized_keys "${name}" "${f}" "${i}"

        if [ "${sudo}" = "true" ]; then
            if desktop_governance_governed; then
                # GOVERNED image: do NOT write a static /etc/sudoers.d grant. A
                # static grant would confer STANDING root independent of the OIDC
                # claim/mapper/polkit and could never be revoked at the IdP. On these
                # images sudo flows SOLELY through the `desktop-sudo` group/polkit
                # claim (provision_desktop_governance installs the gate). The
                # KEYS `sudo:true` is honored as IdP-claim eligibility, not as a
                # device-local sudoers entry.
                log "desktop-governance: governed image — SUPPRESSING static /etc/sudoers.d grant for ${name} (sudo via desktop-sudo SSO claim only)"
            else
                mkdir -p /etc/sudoers.d
                if [ "${nopw}" = "true" ]; then
                    echo "${name} ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/10-${name}"
                else
                    echo "${name} ALL=(ALL) ALL" > "/etc/sudoers.d/10-${name}"
                fi
                chmod 0440 "/etc/sudoers.d/10-${name}"
                log "Granted sudo to ${name} (nopasswd=${nopw})"
            fi
        fi
        mark_keys_users
    done

    # root account
    if jq -e '.root' "${f}" >/dev/null 2>&1; then
        local rhash rlocked
        rhash="$(jq -r '.root.password_hash // ""' "${f}")"
        rlocked="$(jq -r '.root.locked // false' "${f}")"
        # HARDENED DEFAULT: with .root.locked=true (or no hash supplied) root login
        # is DISABLED — `passwd -l root` locks the password field and PermitRootLogin
        # prohibit-password (sshd hardened.conf) already blocks root password SSH.
        # Only an explicit non-empty .root.password_hash with locked!=true enables it.
        if [ "${rlocked}" = "true" ] || [ -z "${rhash}" ]; then
            passwd -l root >/dev/null 2>&1 && log "root login LOCKED (passwd -l root — no root password)" \
                || warn "failed to lock root account"
        else
            printf 'root:%s\n' "${rhash}" | chpasswd -e && log "Set root password hash"
        fi
        install_root_keys "${f}"
        mark_keys_users
    fi
}

# ── BFF dial account (hugmesh-generator#367) ────────────────────────────────────
# gen-provision-keys.sh stages the BFF dial PUBLIC key at ssh/<dial_user>.authorized_keys
# (default dial user bff-dial; a non-default name is recorded in ssh/dial_user). Nothing
# else creates that account, and install_authorized_keys returns silently for a user that
# does not exist, so without this step sshd (PasswordAuthentication no) refuses the dial.
# The account is created UNPRIVILEGED: no supplementary groups (so not wheel), no sudoers.d
# entry, a '*' password field (no password can ever match; key login only). Operator
# decision 2026-12-10: no sudo at all; the account is confined by sshd to ONE forced
# command, /usr/sbin/hugmesh-dial-shell (an interactive shell for the terminal, or the
# flatpak one-click install, nothing else), through a Match User drop-in.
DIAL_USER_DEFAULT="bff-dial"
DIAL_SSHD_DROPIN="${DIAL_SSHD_DROPIN:-/etc/ssh/sshd_config.d/60-hugmesh-dial.conf}"
DIAL_SHELL_WRAPPER="/usr/sbin/hugmesh-dial-shell"
provision_dial_user() {
    local user="${DIAL_USER_DEFAULT}" marker="${BASE}/ssh/dial_user" named
    if [ -f "${marker}" ]; then
        named="$(tr -d ' \t\r\n' < "${marker}")"
        [ -n "${named}" ] && user="${named}"
    fi
    if [ "${user}" = "root" ] || ! [[ "${user}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        warn "dial user '${user}' is not a valid unprivileged account name — not creating it"
        return 0
    fi
    [ -f "${BASE}/ssh/${user}.authorized_keys" ] || return 0   # dial not staged on this KEYS media

    if id "${user}" >/dev/null 2>&1; then
        if [ "$(id -u "${user}" 2>/dev/null)" = "0" ]; then
            warn "dial user '${user}' has uid 0 — refusing to install the BFF dial key for it"
            return 0
        fi
        log "Dial user ${user} already exists"
    else
        useradd -m -s /bin/bash -c "HugMesh BFF dial (no sudo)" "${user}" \
            && log "Created dial user ${user}" \
            || { warn "useradd ${user} failed"; return 0; }
        usermod -p '*' "${user}" >/dev/null 2>&1 \
            || warn "could not set a non-login password field for ${user}"
    fi
    # Confine the account: every login of this user runs the wrapper, whatever the client
    # asked for, and nothing can be forwarded. The Match block is the whole file, so it
    # cannot leak onto other users. Written before the key is installed: a key that works
    # without the confinement must never exist.
    if ! { [ -x "${DIAL_SHELL_WRAPPER}" ] || [ -n "${DIAL_SHELL_WRAPPER_TEST:-}" ]; }; then
        warn "dial user ${user}: ${DIAL_SHELL_WRAPPER} is missing from this image — not installing the dial key (it would be unconfined)"
        return 0
    fi
    mkdir -p "$(dirname "${DIAL_SSHD_DROPIN}")" 2>/dev/null || true
    {
        echo "# written by keys-provision (hugmesh-generator#367): the BFF dial account runs one command"
        echo "Match User ${user}"
        echo "    ForceCommand ${DIAL_SHELL_WRAPPER}"
        echo "    PermitTTY yes"
        echo "    AllowTcpForwarding no"
        echo "    AllowStreamLocalForwarding no"
        echo "    AllowAgentForwarding no"
        echo "    X11Forwarding no"
        echo "    PermitTunnel no"
        echo "    PermitUserRC no"
    } > "${DIAL_SSHD_DROPIN}" && chmod 0644 "${DIAL_SSHD_DROPIN}" \
        || { warn "could not write ${DIAL_SSHD_DROPIN} — not installing the dial key"; return 0; }
    # A running sshd only reads this at reload; the first-boot order normally starts it later.
    { rc-service sshd reload || systemctl reload sshd; } >/dev/null 2>&1 || true
    install_authorized_keys "${user}" /dev/null 0
}

# ── superadmin DEVICE password (FD-04 / FD-06 superadmin client variant) ────────
# A superadmin CLIENT device (built with `--person-role superadmin`) bakes the marker
# /etc/hugmesh/device-password-required. Here we set that device's interactive
# login password from a SALTED+HASHED value supplied on the KEYS USB — the plaintext
# NEVER touches git or the image (same custody model as the Casdoor superadmin-seed).
# Precedence: manifest `.client.device_password_hash`, else KEYS `secrets/device-
# password.hash`. The value must be a crypt(3) hash (e.g. `mkpasswd -m sha512crypt`
# or `-m yescrypt`). FD-07 LUKS keyslot enrollment from this password is a separate
# increment; here it sets the local account password only. See docs/CLIENT-IMAGES.md.
DEVPW_MARKER="/etc/hugmesh/device-password-required"
provision_device_password() {
    [ -f "${DEVPW_MARKER}" ] || return 0
    local user hash
    user="$(resolve_ssh_user)"          # the superadmin account on this device
    hash="$(jqm '.client.device_password_hash // ""')"
    if { [ -z "${hash}" ] || [ "${hash}" = "null" ]; } && [ -f "${BASE}/secrets/device-password.hash" ]; then
        hash="$(tr -d ' \n' < "${BASE}/secrets/device-password.hash")"
    fi
    if [ -z "${hash}" ] || [ "${hash}" = "null" ]; then
        warn "superadmin device requires a device password but none supplied (.client.device_password_hash or KEYS secrets/device-password.hash) — leaving login unset"
        return 0
    fi
    # crypt(3) hashes begin with $<id>$ ($6$=sha512crypt, $y$=yescrypt, $2b$=bcrypt).
    # Refuse to apply a bare plaintext value (would be set verbatim by chpasswd -e).
    case "${hash}" in
        \$*\$*) ;;
        *) warn "device_password_hash is not a crypt(3) hash ('\$id\$...') — refusing to apply"; return 0 ;;
    esac
    id "${user}" >/dev/null 2>&1 || { warn "device-password: target user '${user}' does not exist yet — skipping"; return 0; }
    printf '%s:%s\n' "${user}" "${hash}" | chpasswd -e \
        && log "Set superadmin DEVICE password for ${user} (from KEYS hash; plaintext never stored)" \
        || warn "failed to set device password for ${user}"
}

install_authorized_keys() {
    local name="$1" f="$2" i="$3"
    local home ssh_dir tmp
    home="$(getent passwd "${name}" | cut -d: -f6)"
    [ -n "${home}" ] || return 0
    ssh_dir="${home}/.ssh"; tmp="$(mktemp)"

    jq -r ".users[$i].ssh_authorized_keys // [] | .[]" "${f}" 2>/dev/null >> "${tmp}"
    local akf
    akf="$(jq -r ".users[$i].ssh_authorized_keys_file // \"\"" "${f}" 2>/dev/null)"
    [ -n "${akf}" ] && [ -f "${BASE}/${akf}" ] && cat "${BASE}/${akf}" >> "${tmp}"
    # Convention: ssh/<name>.authorized_keys
    [ -f "${BASE}/ssh/${name}.authorized_keys" ] && cat "${BASE}/ssh/${name}.authorized_keys" >> "${tmp}"

    if [ -s "${tmp}" ]; then
        mkdir -p "${ssh_dir}"
        sort -u "${tmp}" > "${ssh_dir}/authorized_keys"
        chmod 0700 "${ssh_dir}"; chmod 0600 "${ssh_dir}/authorized_keys"
        chown -R "${name}:" "${ssh_dir}"
        log "Installed $(wc -l < "${ssh_dir}/authorized_keys") authorized key(s) for ${name}"
    fi
    rm -f "${tmp}"
}

install_root_keys() {
    local f="$1" tmp; tmp="$(mktemp)"
    ROOT_KEYS_HANDLED=1
    jq -r '.root.ssh_authorized_keys // [] | .[]' "${f}" 2>/dev/null >> "${tmp}"
    [ -f "${BASE}/ssh/root.authorized_keys" ] && cat "${BASE}/ssh/root.authorized_keys" >> "${tmp}"
    if [ -s "${tmp}" ]; then
        mkdir -p /root/.ssh
        sort -u "${tmp}" > /root/.ssh/authorized_keys
        chmod 0700 /root/.ssh; chmod 0600 /root/.ssh/authorized_keys
        log "Installed root authorized key(s)"
        root_keys_ssh_reachability_note
    fi
    rm -f "${tmp}"
}

# ── Break-glass root key without a users block ──────────────────────
# gen-provision-keys.sh gives a WORKER stick no users.json, only
# ssh/root.authorized_keys (its "break-glass SSH" key). install_root_keys used to
# run only from provision_users, AFTER its "No users.json" / "No .users/.root"
# early returns, so on exactly those sticks the key was never installed and the
# documented break-glass path did not exist. Install it here when provision_users
# did not already handle root's keys (a .root block wins: it may add keys of its
# own, and calling install_root_keys again with no .root would drop them).
provision_root_breakglass() {
    [ "${ROOT_KEYS_HANDLED:-0}" = 1 ] && return 0
    [ -s "${BASE}/ssh/root.authorized_keys" ] || return 0
    log "No .root block — installing the break-glass ssh/root.authorized_keys for root"
    install_root_keys /dev/null
}

# The key alone is not a way in: sshd must also permit root key logins AND read
# root's authorized_keys file. Say so when it will not, instead of leaving an
# unusable "break-glass" key in place silently.
#
# sshd_global_value <keyword>: the value sshd takes for <keyword> outside any
# Match block. sshd keeps the FIRST value it reads, drop-ins first (sshd_config
# Includes sshd_config.d/*.conf at its top), and accepts `Keyword value`,
# `Keyword=value` and `Keyword = value` with the keyword in any case. A Match block
# ends at the end of the file it is in (an Include restores the outer scope), so
# each file is read only up to its first Match line: break-glass.conf's
# loopback-only `AuthorizedKeysFile` must not count as the node-wide one.
sshd_global_value() {
    local kw f prog
    kw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    # ONE line on purpose: tests/scripts/eso_provider_refs.py tracks quotes per line,
    # so the braces of a multi-line awk program read to it as an unclosed shell
    # group that gates the rest of this file (test-eso-provider-refs.sh goes red).
    prog='{ sub(/[ \t]*=[ \t]*/, " ") }; tolower($1) == "match" { exit }; tolower($1) == kw { v = $2; gsub(/"/, "", v); print tolower(v); found = 1; exit }; END { exit !found }'
    for f in /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config; do
        [ -r "${f}" ] || continue
        awk -v kw="${kw}" "${prog}" "${f}" && return 0
    done
    return 0
}

# device_registry_owner_type: ADMIN on a registry-enforced (mesh-extension) node,
# else SUPERADMIN — the one decision provision_device_registry acts on.
device_registry_owner_type() {
    local owner_type image_type
    owner_type="$(jqm '.device_registry.owner_type // ""')"
    image_type="$(jqm '.device_registry.image_type // ""')"
    if [ -z "${owner_type}" ] || [ "${owner_type}" = "null" ]; then
        case "${image_type}" in
            mesh-extension) owner_type="ADMIN" ;;
            *)              owner_type="SUPERADMIN" ;;   # primary/client/unknown
        esac
    fi
    printf '%s\n' "${owner_type}"
}

root_keys_ssh_reachability_note() {
    local v akf
    v="$(sshd_global_value PermitRootLogin)"
    akf="$(sshd_global_value AuthorizedKeysFile)"
    if [ "${akf}" = none ]; then
        warn "root has authorized key(s), but sshd has 'AuthorizedKeysFile none' (device-registry enforcement): /root/.ssh/authorized_keys is NOT consulted over SSH. Recovery is the console-only /etc/ssh/break-glass.keys, or a key the device registry licenses for this node."
        return 0
    fi
    if ! ${STANDALONE_IMG:-false} && [ "$(device_registry_owner_type)" = ADMIN ]; then
        warn "root has authorized key(s), but this is a registry-enforced (mesh-extension) node: on the first verified registry sync sshd switches to 'AuthorizedKeysFile none' and /root/.ssh/authorized_keys stops being consulted. Recovery is then the console-only /etc/ssh/break-glass.keys, or a key the device registry licenses for this node."
        return 0
    fi
    case "${v:-prohibit-password}" in
        no) warn "root has authorized key(s), but sshd has 'PermitRootLogin no': the key is NOT usable over SSH. Build with a root-login setting of prohibit-password to make it a break-glass login, or add a key-only admin user to the KEYS users.json." ;;
        *) log "sshd PermitRootLogin=${v:-prohibit-password (sshd default)}: the root key is usable over SSH" ;;
    esac
}

# ── SSH host keys supplied on KEYS ─────────────────────────────────
provision_ssh_host_keys() {
    [ -d "${BASE}/ssh/host" ] || return 0
    log "Installing pre-generated SSH host keys"
    cp -f "${BASE}/ssh/host/"ssh_host_*_key      /etc/ssh/ 2>/dev/null || true
    cp -f "${BASE}/ssh/host/"ssh_host_*_key.pub  /etc/ssh/ 2>/dev/null || true
    chmod 0600 /etc/ssh/ssh_host_*_key      2>/dev/null || true
    chmod 0644 /etc/ssh/ssh_host_*_key.pub  2>/dev/null || true
    # A stick made before P-384 host keys carries an Ed25519 one that clients have pinned: keep
    # serving it on this node. sshd takes the first HostKeyAlgorithms it reads, so 05- wins.
    if [ -f "${BASE}/ssh/host/ssh_host_ed25519_key" ]; then
        mkdir -p /etc/ssh/sshd_config.d
        printf '%s\n' 'HostKey /etc/ssh/ssh_host_ed25519_key' \
            'HostKeyAlgorithms ecdsa-sha2-nistp384,ssh-ed25519' \
            > /etc/ssh/sshd_config.d/05-pinned-ed25519-host-key.conf
        warn "SSH: this stick pins an Ed25519 host key (NIST disallows it after 2027-12-31); re-mint the stick to move to P-384"
    fi
}

# ── Hostname / timezone ────────────────────────────────────────────
provision_identity() {
    local hn tz
    hn="$(jqm '.hostname // ""')"
    if [ -n "${hn}" ] && [ "${hn}" != "null" ]; then
        # hn (.hostname) is written into the root-dot-sourced KEY="VALUE" file
        # /etc/conf.d/hostname (an OpenRC conf.d file sourced as root), passed to
        # `hostname`, and used as /etc/hostname. Validate fail-closed as an RFC-1123
        # hostname/FQDN (labels of [A-Za-z0-9] + internal hyphens, dot-separated, each
        # label <=63 and total <=253) — this rejects the '"' / '$' / '`' / ';' /
        # newline that would break out of the dot-sourced conf.d line. Skip on invalid.
        if [ "${#hn}" -le 253 ] && \
           [[ "${hn}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
            echo "${hn}" > /etc/hostname
            mkdir -p /etc/conf.d
            echo "hostname=\"${hn}\"" > /etc/conf.d/hostname
            hostname "${hn}" 2>/dev/null || true
            log "Hostname set to ${hn}"
        else
            warn "hostname '${hn}' is not a valid RFC-1123 hostname/FQDN — skipping (leaving default)"
        fi
    fi
    tz="$(jqm '.timezone // ""')"
    if [ -n "${tz}" ] && [ "${tz}" != "null" ] && [ -f "/usr/share/zoneinfo/${tz}" ]; then
        echo "${tz}" > /etc/timezone
        ln -sf "/usr/share/zoneinfo/${tz}" /etc/localtime
        log "Timezone set to ${tz}"
    fi
}

# ── Networking (Wi-Fi + NetworkManager keyfiles) ───────────────────
provision_network() {
    local nm_dir="/etc/NetworkManager/system-connections"
    mkdir -p "${nm_dir}"

    # Copy any *.nmconnection profiles verbatim
    local _nm_ids=() _nm_f _nm_id
    if ls "${BASE}/network/"*.nmconnection >/dev/null 2>&1; then
        cp -f "${BASE}/network/"*.nmconnection "${nm_dir}/"
        chmod 0600 "${nm_dir}/"*.nmconnection
        log "Installed NetworkManager connection profile(s)"
        for _nm_f in "${BASE}/network/"*.nmconnection; do
            _nm_id="$(sed -n 's/^id=//p' "${_nm_f}" 2>/dev/null | head -1)"
            # A profile that opts out of autoconnect is staged, not activated.
            grep -qix 'autoconnect=false' "${_nm_f}" 2>/dev/null && continue
            [ -n "${_nm_id}" ] && _nm_ids+=("${_nm_id}")
        done
    fi

    # Convenience: synthesise a Wi-Fi profile from JSON
    local ssid psk country
    ssid="$(jqm '.network.wifi.ssid // ""')"
    psk="$(jqm '.network.wifi.psk // ""')"
    country="$(jqm '.network.wifi.country // "US"')"
    if [ -n "${ssid}" ] && [ "${ssid}" != "null" ]; then
        # ssid (.network.wifi.ssid) is used as a FILENAME ("${ssid}.nmconnection")
        # and as NetworkManager keyfile INI keys (id=/ssid=). Reject path traversal
        # ('/', '..'), newlines and control chars, and bound the length (IEEE-802.11
        # SSIDs are <=32 octets) fail-closed so a manifest value cannot escape the
        # connections dir or inject extra INI lines/sections. Skip the whole profile
        # (and the wpa_supplicant country write below) on a malformed SSID.
        if [ "${#ssid}" -gt 32 ] || [[ "${ssid}" == *".."* ]] \
           || [[ ! "${ssid}" =~ ^[[:print:]]+$ ]] || [[ "${ssid}" == *"/"* ]]; then
            warn "Wi-Fi SSID '${ssid}' contains a path separator/control char or is too long — skipping Wi-Fi profile"
            return 0
        fi
        # psk (.network.wifi.psk) is written verbatim as `psk=${psk}` in the keyfile INI below.
        # A newline/control char would inject arbitrary INI directives/sections into the root
        # 0600 profile (the SSID above is already fenced for exactly this INI-injection class).
        # Require a valid WPA secret — 8-63 printable chars (passphrase) OR 64 hex (raw PSK) —
        # fail-closed; skip the whole profile on a malformed psk, mirroring the SSID guard.
        if [ -n "${psk}" ] && [ "${psk}" != "null" ] \
           && ! { [ "${#psk}" -ge 8 ] && [ "${#psk}" -le 63 ] && [[ "${psk}" =~ ^[[:print:]]+$ ]]; } \
           && [[ ! "${psk}" =~ ^[0-9A-Fa-f]{64}$ ]]; then
            warn "Wi-Fi psk is not a valid WPA passphrase (8-63 printable chars) or 64-hex PSK — skipping Wi-Fi profile"
            return 0
        fi
        cat > "${nm_dir}/${ssid}.nmconnection" <<EOF
[connection]
id=${ssid}
type=wifi
autoconnect=true

[wifi]
mode=infrastructure
ssid=${ssid}

[wifi-security]
key-mgmt=wpa-psk
psk=${psk}

[ipv4]
method=auto

[ipv6]
method=auto
EOF
        chmod 0600 "${nm_dir}/${ssid}.nmconnection"
        # country (.network.wifi.country) is written as an unquoted KEY=VALUE into the
        # root-dot-sourced /etc/conf.d/wpa_supplicant (an OpenRC conf.d file sourced as
        # root). Validate fail-closed as an ISO-3166-1 alpha-2 code (exactly two ASCII
        # letters) — this rejects the whitespace / ';' / '$(...)' / '`...`' / newline
        # that would break out of the sourced KEY=VALUE line. Skip on invalid.
        if [[ "${country}" =~ ^[A-Za-z]{2}$ ]]; then
            echo "country=${country}" > /etc/conf.d/wpa_supplicant 2>/dev/null || true
        else
            warn "Wi-Fi country '${country}' is not an ISO-3166 alpha-2 code — skipping wpa_supplicant country write"
        fi
        log "Configured Wi-Fi for SSID ${ssid}"
    fi
    nm_apply_profiles "${_nm_ids[@]+"${_nm_ids[@]}"}"
}

# nm_apply_profiles [ID...] — make the profiles just written LIVE on this boot.
# NetworkManager is already running by now (keys-provision `use net`), and it does
# NOT watch keyfiles (NM 1.58 in the image): a profile copied above was invisible
# until the next reboot. The headscale join and the kubeadm join run later in THIS
# boot over exactly such a KEYS-supplied static profile (a mesh NIC on an L2 with no
# DHCP), so a worker dialled a control server through a NIC with no address — and
# `tailscale up` waited on it forever, before sshd. Reload, then bring each profile
# up, bounded (an absent interface must not stall provisioning). Best-effort.
nm_apply_profiles() {
    have nmcli || return 0
    nmcli general status >/dev/null 2>&1 || return 0
    nmcli connection reload 2>/dev/null \
        && log "NetworkManager reloaded its connection profiles" \
        || { warn "nmcli connection reload failed — new profiles apply at next boot"; return 0; }
    local _id
    for _id in "$@"; do
        if nmcli --wait 20 connection up id "${_id}" >/dev/null 2>&1; then
            log "NetworkManager profile '${_id}' is up"
        else
            warn "NetworkManager profile '${_id}' did not come up within 20s (no such interface yet?) — left to autoconnect"
        fi
    done
}

# ── Arbitrary certificates / files ─────────────────────────────────
provision_files() {
    jqe '.files' || return 0
    local n i
    n="$(jqm '.files | length')"
    for ((i = 0; i < n; i++)); do
        local src dst mode owner
        src="$(jqm ".files[$i].src")"
        dst="$(jqm ".files[$i].dest")"
        mode="$(jqm ".files[$i].mode // \"0644\"")"
        owner="$(jqm ".files[$i].owner // \"root:root\"")"
        [ -n "${src}" ] && [ -n "${dst}" ] || continue
        [ -f "${BASE}/${src}" ] || { warn "file src missing: ${src}"; continue; }
        mkdir -p "$(dirname "${dst}")"
        cp -f "${BASE}/${src}" "${dst}"
        chmod "${mode}" "${dst}"; chown "${owner}" "${dst}" 2>/dev/null || true
        log "Installed ${dst} (mode ${mode}, owner ${owner})"
    done
}

# ── KEYS/certs -> the system trust store ───────────────────────────
# Its OWN step, called from main() right after provision_files, for EVERY manifest —
# standalone images included (a CA the operator put on the stick is meant to be
# trusted; nothing about a trust anchor is mesh-specific), so it sits above the
# `if ! ${STANDALONE_IMG}` block on purpose.
# It used to be the tail of provision_files(), below that function's
# `jqe '.files' || return 0` — so it only ever ran for a manifest that carried a
# `files` list (the backend / control-plane examples). Every CLIENT manifest
# (KEYS profile `host`: desktop, laptop, chromebook — keys-template/examples/
# provision.host.json) and the frontend profile have no `files` key, and a desktop
# provisioned from such a stick never trusted the mesh CA on it, while the Studio's
# cloud Domains step (CLIENT_CA_INHERITANCE_NOTE) said it did. Now the stick's
# certs/ folder is imported whether or not the manifest lists files — which is what
# "the client trusts exactly the certificate authorities on the stick" means. For a
# manifest WITH a files list nothing changes: the same copies, in the same order.
# studio/tests/test_keys_provision_certs.py EXECUTES this against the host-profile
# manifest and pins main()'s call order, so moving it back under a `.files` gate, or
# dropping the call from main(), makes that file red; tests/boot/emulate-firstboot.sh
# runs the unstubbed engine in a container and tests/qemu/verify-client.sh asserts it
# on a real client image.
provision_certs() {
    # Bulk: drop everything in KEYS/certs into the system trust anchors
    if ls "${BASE}/certs/"* >/dev/null 2>&1; then
        mkdir -p /usr/local/share/ca-certificates
        cp -f "${BASE}/certs/"*.crt /usr/local/share/ca-certificates/ 2>/dev/null || true
        cp -f "${BASE}/certs/"*.pem /usr/local/share/ca-certificates/ 2>/dev/null || true
        # Private keys (certs/*.key -> /etc/ssl/keys, 0600) are copied ONLY for a
        # manifest that carries a `files` list — exactly the manifests that got them
        # before this step existed (backend / control-plane). A client, frontend or
        # standalone stick (no `files` list, or no provision.json) gets the trust
        # anchors above and nothing else: a stick that carries certs/cluster-ca.key
        # (the pki custody material) must not put the CA private key on a desktop just
        # because the CA certificate is now imported there.
        if jqe '.files'; then
            mkdir -p /etc/ssl/keys
            cp -f "${BASE}/certs/"*.key /etc/ssl/keys/ 2>/dev/null && chmod 0600 /etc/ssl/keys/* || true
        fi
        have update-ca-certificates && update-ca-certificates 2>/dev/null || true
        log "Imported certificates from KEYS/certs"
    fi
}

# ── Headscale (self-hosted Tailscale control server) ───────────────
# headscale_policy_unprivileged_ssh_sources <policy.hujson>
# Prints, one per line, every Tailscale SSH source (an ssh rule's src entry) that is
# not tag:superadmin. Exit 0 = the policy was read (empty output means every ssh rule
# names tag:superadmin only); exit 1 = it could not be read, so nothing can be said.
# WHY: Tailscale SSH (`tailscale up --ssh`, on by default) answers :22 itself, so the
# device's sshd key checks are not on that path; whoever an ssh rule names as src gets
# a session as the privileged user. tag:hugmesh and the role tags are self-applied by
# every node that holds a pre-auth key, and autogroup:member, "*" and the "hugmesh"
# user are every node too, so any of them as src gives every member a privileged
# session as soon as anything opens :22 to members (measured on headscale 0.23.0 +
# tailscale 1.78.1). tag:superadmin is owned by nobody and only
# hugmesh-headscale-forcetags assigns it, so it is the one source allowed. (An
# ownerless tag is not enough on its own: tag:mesh_<id> is ownerless too, and the
# control node forces it on EVERY node.)
# The policy is read the way headscale reads it: headscale's Go JSON decoder matches
# member names case-insensitively ("SSH", "Src") and takes repeated members, so jq
# streams the document and every member whose name folds to "ssh" (top level) or
# "src" (in a rule) counts, every repeat included. A member name with a non-ASCII
# character at either level (Go also folds some of those, e.g. U+017F to "s"), an
# ssh member that is not a list of objects, or a src that is not a list of strings
# makes the policy unreadable. Same line-comment strip as the owner check below.
headscale_policy_unprivileged_ssh_sources() {
    sed -e 's#//.*$##' "$1" 2>/dev/null | jq -ner --stream '
        [inputs | select(length == 2)] as $leaves
        | if ($leaves | length) == 0 then error("empty policy") else . end
        | if any($leaves[]; (.[0] | length) == 0 or (.[0][0] | type) != "string") then error("not an object") else . end
        | if any($leaves[]; .[0][0] | explode | any(. > 127)) then error("non-ASCII member name") else . end
        | [$leaves[] | select((.[0][0] | ascii_downcase) == "ssh")] as $ssh
        | if any($ssh[]; ((.[0] | length) == 1 and .[1] != [] and .[1] != null)
                         or ((.[0] | length) > 1 and (.[0][1] | type) != "number")
                         or ((.[0] | length) == 2 and .[1] != {})
                         or ((.[0] | length) > 2 and (.[0][2] | type) != "string"))
          then error("ssh is not a list of rules") else . end
        | if any($ssh[]; (.[0] | length) > 2 and (.[0][2] | explode | any(. > 127))) then error("non-ASCII member name in an ssh rule") else . end
        | [$ssh[] | select((.[0] | length) > 2 and (.[0][2] | ascii_downcase) == "src")] as $src
        | if any($src[]; ((.[0] | length) == 3 and .[1] != [] and .[1] != null)
                         or ((.[0] | length) == 4 and ((.[0][3] | type) != "number" or (.[1] | type) != "string"))
                         or (.[0] | length) > 4)
          then error("src is not a list of strings") else . end
        | [$src[] | select((.[0] | length) == 4) | .[1] | select(. != "tag:superadmin")] | unique[]' 2>/dev/null
    local rc=$?
    # jq -e exits 4 when there was no output at all (a clean policy) — that is a read.
    [ "${rc}" -eq 0 ] || [ "${rc}" -eq 4 ]
}

# headscale_policy_narrow_ssh_sources <policy.hujson>: rewrite the file in place with
# every ssh source but tag:superadmin removed, under every spelling headscale reads
# (see above), and every ssh rule left with no source dropped. Top-level members with
# a non-ASCII name go too. The result must pass headscale_policy_unprivileged_ssh_sources
# before it replaces the file (temp file + rename). Comments are lost. Returns 1, file
# untouched, when the policy cannot be parsed or the result is not clean.
headscale_policy_narrow_ssh_sources() {
    local f="$1" tmp="$1.ssh-narrowed.$$" left=""
    if sed -e 's#//.*$##' "${f}" 2>/dev/null | jq '
            if type != "object" then error("not an object") else . end
            | with_entries(select(.key | explode | all(. <= 127)))
            | with_entries(
                if (.key | ascii_downcase) == "ssh" then
                    .value |= (if type == "array" then
                        [ .[] | select(type == "object")
                          | with_entries(select(.key | explode | all(. <= 127)))
                          | with_entries(if (.key | ascii_downcase) == "src" then
                                .value |= (if type == "array" then map(select(. == "tag:superadmin")) else [] end)
                              else . end)
                          | select(any(to_entries[]; (.key | ascii_downcase) == "src" and (.value | length) > 0)) ]
                      else [] end)
                else . end)' > "${tmp}" 2>/dev/null \
       && left="$(headscale_policy_unprivileged_ssh_sources "${tmp}")" && [ -z "${left}" ] \
       && mv -f "${tmp}" "${f}" 2>/dev/null; then
        return 0
    fi
    rm -f "${tmp}" 2>/dev/null
    return 1
}

# headscale_guard_ssh_sources <policy.hujson> <policy.bootstrap.hujson>: the KEYS-stick
# guard for Tailscale SSH sources. Runs before the security-tag owner check in
# provision_headscale, on the policy headscale is about to load AND on the bootstrap
# policy that check falls back on (a stick's *.hujson are copied over /etc/headscale,
# so the "baked" bootstrap can be the stick's too):
#   * a bootstrap that names any ssh source but tag:superadmin is narrowed in place,
#     or set aside (renamed *.refused) when it cannot be, so nothing falls back on it;
#   * a policy that does is NOT loaded as is: the (now clean) bootstrap is staged in
#     its place, else the policy itself is narrowed;
#   * a policy that cannot be read is replaced by a clean bootstrap when there is
#     one. Otherwise it is left to the owner check below, which handles an unreadable
#     policy the same way, and this returns 1.
headscale_guard_ssh_sources() {
    local policy="$1" boot="$2" found="" readable=1
    if [ -f "${boot}" ]; then
        found="$(headscale_policy_unprivileged_ssh_sources "${boot}")" || readable=0
        if [ "${readable}" = 0 ] || [ -n "${found}" ]; then
            if [ "${readable}" = 1 ] && headscale_policy_narrow_ssh_sources "${boot}"; then
                warn "headscale: ${boot} granted Tailscale SSH to non-privileged source(s): $(printf '%s' "${found}" | tr '\n' ' ')— removed them (only tag:superadmin may be an ssh source)"
            elif mv -f "${boot}" "${boot}.refused" 2>/dev/null; then
                warn "headscale: ${boot} grants Tailscale SSH to a non-privileged source or cannot be read, and could not be narrowed — set aside as ${boot}.refused"
            else
                warn "headscale: ${boot} grants Tailscale SSH to a non-privileged source and could neither be narrowed nor set aside"
            fi
        fi
    fi
    [ -f "${policy}" ] || return 0
    found="" readable=1
    found="$(headscale_policy_unprivileged_ssh_sources "${policy}")" || readable=0
    [ "${readable}" = 1 ] && [ -z "${found}" ] && return 0
    if [ "${readable}" = 0 ]; then
        warn "headscale: ${policy} could not be parsed to check its Tailscale SSH sources — not loading it as is"
    else
        warn "headscale: ${policy} grants Tailscale SSH to non-privileged source(s): $(printf '%s' "${found}" | tr '\n' ' ')— every node holding a pre-auth key could open a session as the privileged user; not loading it as is"
    fi
    local boot_found=""
    if [ -f "${boot}" ] && boot_found="$(headscale_policy_unprivileged_ssh_sources "${boot}")" \
       && [ -z "${boot_found}" ] && cp -f "${boot}" "${policy}"; then
        warn "headscale: staged the baked BOOTSTRAP policy instead — fix the KEYS headscale/policy.hujson (ssh rules name tag:superadmin only)"
        return 0
    fi
    if [ "${readable}" = 1 ] && headscale_policy_narrow_ssh_sources "${policy}"; then
        warn "headscale: no clean bootstrap policy — removed the non-privileged ssh source(s) from ${policy} instead"
        return 0
    fi
    warn "headscale: ${policy} — no clean bootstrap policy and its ssh sources could not be narrowed; the owner check decides what is loaded"
    return 1
}

# headscale_policy_owned_security_tags <policy.hujson>
# Prints, one per line, every SECURITY tag (tag:superadmin, tag:mesh_*, tag:dev_*,
# tag:dom_*) that the policy gives ANY owner. Exit 0 = the policy was read (an empty
# output means it is clean); exit 1 = it could not be parsed, so nothing can be said
# about it. WHY: headscale 0.23 grants a node every advertised tag its own user owns
# IN ADDITION to the tags the control node forces on it. Every pre-auth key is minted
# for a user, so a security tag with an owner is one any key holder can claim for
# themselves (tag:superadmin is the SSH source of the always-on superadmin rule).
# Security tags take an EMPTY owner list and only hugmesh-headscale-forcetags assigns
# them. The comment strip is the same line-comment strip the policy tooling uses.
# The policy is read the way headscale reads it, not the way a plain jq query does.
# headscale's Go JSON decoder matches a member name to its tagOwners field
# case-insensitively, and MERGES a repeated tagOwners object into the first one, where
# jq keeps only the last. Measured on headscale 0.23.0: owners placed under
# "TagOwners", or in the first of two tagOwners members, granted a self-advertised
# tag:superadmin while `.tagOwners` read clean. So jq streams the document: every
# top-level member whose name folds to "tagowners" counts, every repeat counts, and a
# top-level name with a non-ASCII character (Go also folds some of those, e.g. U+017F
# to "s") or an empty document makes the policy unreadable.
headscale_policy_owned_security_tags() {
    sed -e 's#//.*$##' "$1" 2>/dev/null | jq -ner --stream '
        [inputs | select(length == 2)] as $leaves
        | if ($leaves | length) == 0 then error("empty policy") else . end
        | if any($leaves[]; (.[0] | length) == 0 and (.[1] | type) != "object") then error("not an object") else . end
        | if any($leaves[]; (.[0] | length) > 0 and (.[0][0] | type) != "string") then error("not an object") else . end
        | if any($leaves[]; (.[0] | length) > 0 and (.[0][0] | explode | any(. > 127))) then error("non-ASCII member name") else . end
        | [$leaves[] | select((.[0] | length) > 0 and (.[0][0] | ascii_downcase) == "tagowners")] as $to
        | if any($to[]; ((.[0] | length) == 1 and .[1] != null and .[1] != {})
                         or ((.[0] | length) > 1 and (.[0][1] | type) != "string"))
          then error("tagOwners is not an object") else . end
        | [$to[] | select((.[0] | length) > 1)
             | select(.[0][1] | test("^tag:(superadmin$|mesh_|dev_|dom_)"))
             | select((.[0] | length) > 2 or (.[1] != [] and .[1] != null))
             | .[0][1]] | unique[]' 2>/dev/null
    local rc=$?
    # jq -e exits 4 when there was no output at all (a clean policy) — that is a read.
    [ "${rc}" -eq 0 ] || [ "${rc}" -eq 4 ]
}

# ── LAN control port: the pki's headscale, reachable from the LAN ─────────
# Before go-live a worker dials http://<pki LAN address>:8080 (resolve_control_
# endpoint). On an ENV=prod x86/rpi5 image firewalld's default zone is `drop` and
# only tailscale0/lo are trusted, so that dial died at the pki's firewall: the
# worker cannot be on the tailnet before it has joined it. This writes the port
# headscale listens on (listen_addr in its config, default 8080) to ONE marker;
# hugmesh-coturn-firewall (boot + 60s cron, the node's firewalld reconciler) then
# admits <port>/tcp from the RFC1918 ranges only — never from anywhere else. A
# listen_addr bound to loopback writes no marker (nothing to admit).
HEADSCALE_LAN_CONTROL_MARKER="${HEADSCALE_LAN_CONTROL_MARKER:-/etc/hugmesh/headscale-lan-control}"
headscale_lan_control_marker() {
    local cfg="$1" la port host
    la="$(sed -n 's/^listen_addr:[[:space:]]*//p' "${cfg}" 2>/dev/null | head -1 | tr -d "\"' ")"
    [ -n "${la}" ] || la="0.0.0.0:8080"
    port="${la##*:}"; host="${la%:*}"
    if ! [[ "${port}" =~ ^[0-9]{1,5}$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
        warn "headscale listen_addr '${la}' has no usable port — no LAN control port admitted"
        rm -f "${HEADSCALE_LAN_CONTROL_MARKER}" 2>/dev/null || true
        return 0
    fi
    case "${host}" in
        127.*|localhost|"[::1]"|::1)
            log "headscale listens on loopback only (${la}) — no LAN control port admitted"
            rm -f "${HEADSCALE_LAN_CONTROL_MARKER}" 2>/dev/null || true
            return 0 ;;
    esac
    mkdir -p "$(dirname "${HEADSCALE_LAN_CONTROL_MARKER}")"
    printf '%s\n' "${port}" > "${HEADSCALE_LAN_CONTROL_MARKER}"
    log "headscale LAN control port ${port}/tcp -> ${HEADSCALE_LAN_CONTROL_MARKER} (admitted from RFC1918 sources by hugmesh-coturn-firewall)"
}

# ── headscale DERP relay: offline-first, public map opt-in ─────────────────────
# Operator decision 2026-11-10 ("Built-in relay on"): the shipped configs turn
# headscale's EMBEDDED DERP server on and ship NO public DERP map (urls: []), so the
# mesh starts and relays with no internet, and headscale itself fetches nothing from
# Tailscale. docs/HEADSCALE-DERP.md is the full write-up. Relaying also needs TLS on
# the server_url listener; the next section (provision_headscale_tls) provides it.
# This step owns the live config's top-level derp: block DECLARATIVELY: whichever
# config is live (baked or KEYS-supplied), the block is rewritten on every run from
# what the provisioning inputs say.
#   1. Region name from the brand's cluster domain (region_code = its first label,
#      region_name = "<domain> embedded relay"). region_id keeps the config's value
#      when it is in the private 900-999 block (else 999), so it never collides with
#      a public region id when the opt-in adds the public map.
#   2. The embedded server is ON. A config that turns it off AND lists DERP relays of
#      its own (derp.urls other than the public map, or derp.paths) runs its own
#      relays, and that choice is kept. Every other "off" is migrated, which is what
#      makes a KEYS stick written before 2026-11-10 (embedded off, only the public
#      map) start offline instead of exiting "initial DERPMap is empty".
#   3. The OPT-IN public map. resolve_headscale_public_derp: provision.json
#      .headscale.public_derp (true/false) wins, else the baked
#      /etc/hugmesh/headscale-public-derp marker (builder --headscale-public-derp /
#      HEADSCALE_PUBLIC_DERP=true), else OFF. ON lists the public map after any URLs
#      of the operator's own and turns derp auto-update on; OFF takes it out again,
#      so switching the opt-in off really switches it off.
#   A rewrite that changes more than the region name first keeps the file as it was
#   in <config>.derp.bak (once: the first, operator-written version is the one worth
#   keeping).
#   4. Records the embedded STUN port in /etc/hugmesh/headscale-derp-stun for the node
#      firewall (hugmesh-coturn-firewall admits exactly that UDP port; nothing else).
HEADSCALE_PUBLIC_DERP_URL="https://controlplane.tailscale.com/derpmap/default"
HEADSCALE_PUBLIC_DERP_MARKER="/etc/hugmesh/headscale-public-derp"
HEADSCALE_DERP_STUN_MARKER="/etc/hugmesh/headscale-derp-stun"

# true|false — is the public Tailscale DERP map opted in for this node?
resolve_headscale_public_derp() {
    local v
    # NOT `// ""`: jq's alternative operator treats an explicit false as absent.
    v="$(jqm 'if .headscale.public_derp == null then "" else (.headscale.public_derp | tostring) end')"
    case "${v}" in
        true|false) echo "${v}"; return 0 ;;
    esac
    if [ -r "${HEADSCALE_PUBLIC_DERP_MARKER}" ] \
       && [ "$(tr -d '[:space:]' < "${HEADSCALE_PUBLIC_DERP_MARKER}" 2>/dev/null)" = "true" ]; then
        echo true; return 0
    fi
    echo false
}

# Prints "<enabled> <stun_port>" read from the derp.server block of a headscale
# config (enabled = true|false; port empty when unset/unparseable).
headscale_derp_server_state() {
    awk '
        /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top); sub_ = "" }
        top == "derp" && /^  [^[:space:]#]/ { sub_ = $1; sub(/:$/, "", sub_) }
        top == "derp" && sub_ == "server" && /^    enabled:/ { en = $2 }
        top == "derp" && sub_ == "server" && /^    stun_listen_addr:/ {
            a = $2; gsub(/["\047]/, "", a); n = split(a, parts, ":"); port = parts[n]
        }
        END { printf "%s %s\n", (en == "true" ? "true" : "false"), port }
    ' "$1" 2>/dev/null
}

# headscale_derp_render <config> <public-url> <opt-in true|false> <region_code> <region_name>
# Rewrites the top-level derp: block in place (see the header). Prints one line per
# semantic change ("note: ..."); exit 0 = written or already right, 1 = not rewritten.
headscale_derp_render() {
    python3 - "$@" <<'PY'
import os, re, sys
path, public, optin, code, name = sys.argv[1:6]
optin = optin == "true"
text = open(path, encoding="utf-8").read()
lines = text.splitlines(keepends=True)
start = next((i for i, l in enumerate(lines) if re.match(r"^derp:\s*(#.*)?$", l)), None)
end = len(lines)
if start is not None:
    end = next((j for j in range(start + 1, len(lines)) if re.match(r"^[^\s#]", lines[j])), len(lines))
    # Blank lines and column-0 comments just above the next key belong to that key.
    while end > start + 1 and (not lines[end - 1].strip() or lines[end - 1].startswith("#")):
        end -= 1
body = lines[start + 1:end] if start is not None else []

def scalar(v):
    v = v.strip()
    if v and v[0] in "\"'":
        k = v.find(v[0], 1)
        return v[1:k] if k > 0 else v[1:]
    return re.sub(r"\s+#.*$", "", v).strip()

def inline_list(v):
    v = re.sub(r"\s+#.*$", "", v.strip())
    if not (v.startswith("[") and v.endswith("]")):
        return [scalar(v)] if v else []
    return [(a or b or c).strip() for a, b, c in
            re.findall(r"\"([^\"]*)\"|'([^']*)'|([^,\s][^,]*)", v[1:-1]) if (a or b or c).strip()]

server, server_keys, urls, paths, other, other_keys = {}, [], [], [], {}, []
cur, ind = None, None
for l in body:
    if not l.strip() or l.lstrip().startswith("#"):
        continue
    m = re.match(r"^(\s+)(\S.*?)\s*$", l.rstrip("\n"))
    if not m:
        continue
    sp, rest = len(m.group(1)), m.group(2)
    ind = sp if ind is None else ind
    km = re.match(r"^([A-Za-z_][A-Za-z0-9_]*):\s*(.*)$", rest)
    if sp == ind:
        cur = km.group(1) if km else None
        if not km or cur == "server":
            continue
        if cur in ("urls", "paths"):
            (urls if cur == "urls" else paths).extend(inline_list(km.group(2)))
        elif cur not in other:
            other[cur] = km.group(2); other_keys.append(cur)
    elif cur == "server" and km and km.group(1) not in server:
        server[km.group(1)] = km.group(2); server_keys.append(km.group(1))
    elif cur in ("urls", "paths"):
        im = re.match(r"^-\s*(.*)$", rest)
        if im:
            (urls if cur == "urls" else paths).append(scalar(im.group(1)))

def q(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'
def bare(s):
    return s if re.fullmatch(r"[A-Za-z0-9_./-]+", s) else q(s)

notes = []
own_urls = [u for u in urls if u != public]
enabled = scalar(server.get("enabled", "false")).lower() == "true"
if not enabled and not (own_urls or paths):
    enabled = True
    notes.append("embedded DERP server turned ON (the config had it off and lists no DERP relays of its own)")
new_urls = own_urls + ([public] if optin else [])
if (public in urls) != optin:
    notes.append("public Tailscale DERP map " + ("listed (opt-in on)" if optin else "removed (opt-in off)"))
rid = scalar(server.get("region_id", ""))
rid = rid if re.fullmatch(r"9[0-9][0-9]", rid) else "999"
aa = scalar(server.get("automatically_add_embedded_derp_region", "true")).lower()
auto = "true" if public in new_urls else (other.get("auto_update_enabled", "false") if own_urls else "false")
block = [
    "derp:\n", "  server:\n",
    "    enabled: %s\n" % ("true" if enabled else "false"),
    "    region_id: %s\n" % rid,
    "    region_code: %s\n" % q(code or scalar(server.get("region_code", "")) or "hugmesh"),
    "    region_name: %s\n" % q(name or scalar(server.get("region_name", "")) or "hugmesh embedded relay"),
    "    stun_listen_addr: %s\n" % q(scalar(server.get("stun_listen_addr", "")) or "0.0.0.0:3478"),
    "    private_key_path: %s\n" % bare(scalar(server.get("private_key_path", "")) or "/var/lib/headscale/derp_server_private.key"),
    "    automatically_add_embedded_derp_region: %s\n" % ("false" if aa == "false" else "true"),
]
canon = {"enabled", "region_id", "region_code", "region_name", "stun_listen_addr",
         "private_key_path", "automatically_add_embedded_derp_region"}
block += ["    %s: %s\n" % (k, server[k]) for k in server_keys if k not in canon]
block.append("  urls: [%s]\n" % ", ".join(q(u) for u in new_urls))
block.append("  paths: [%s]\n" % ", ".join(q(p) for p in paths))
block.append("  auto_update_enabled: %s\n" % scalar(auto))
block.append("  update_frequency: %s\n" % (scalar(other.get("update_frequency", "")) or "24h"))
block += ["  %s: %s\n" % (k, other[k]) for k in other_keys if k not in ("auto_update_enabled", "update_frequency")]
if start is None:
    out = lines + ([] if not lines or lines[-1].endswith("\n") else ["\n"]) + ["\n"] + block
    notes.append("derp: block added (the config had none)")
else:
    out = lines[:start] + block + lines[end:]
new = "".join(out)
if new != text:
    if notes and not os.path.exists(path + ".derp.bak"):
        open(path + ".derp.bak", "w", encoding="utf-8").write(text)
    tmp = path + ".derp.tmp"
    open(tmp, "w", encoding="utf-8").write(new)
    os.chmod(tmp, os.stat(path).st_mode & 0o7777)
    os.replace(tmp, path)
for n in notes:
    print("note: " + n)
PY
}

provision_headscale_derp() {
    local cfg="$1"
    [ -f "${cfg}" ] || return 0

    # 1. Region name from the brand's cluster domain (fail-closed hostname gate, the
    #    same one base_domain uses: no sed metachars, no quotes, no newlines).
    local dom code="" name=""
    dom="$(jqm '.hugmesh.cluster_domain // ""')"
    { [ -z "${dom}" ] || [ "${dom}" = "null" ]; } && [ -r /etc/hugmesh/cluster-domain ] \
        && dom="$(tr -d '[:space:]' < /etc/hugmesh/cluster-domain 2>/dev/null)"
    dom="$(printf '%s' "${dom}" | tr '[:upper:]' '[:lower:]')"
    if [[ "${dom}" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
        code="${dom%%.*}"; name="${dom} embedded relay"
    elif [ -n "${dom}" ] && [ "${dom}" != "null" ]; then
        warn "headscale DERP: cluster domain '${dom}' is not a valid hostname — keeping the configured region name"
    fi

    # 2+3. The whole derp: block, declaratively.
    local pub notes
    pub="$(resolve_headscale_public_derp)"
    if ! command -v python3 >/dev/null 2>&1; then
        warn "headscale DERP: python3 is missing — the derp: block of ${cfg} is left as written"
    elif notes="$(headscale_derp_render "${cfg}" "${HEADSCALE_PUBLIC_DERP_URL}" "${pub}" "${code}" "${name}")"; then
        [ -n "${code}" ] && log "headscale DERP: embedded region named ${code} (${name})"
        [ "${pub}" = true ] && log "headscale DERP: public Tailscale DERP map OPTED IN (${HEADSCALE_PUBLIC_DERP_URL}) next to the embedded region"
        if [ -n "${notes}" ]; then
            while IFS= read -r n; do log "headscale DERP: ${n#note: }"; done <<<"${notes}"
            [ -f "${cfg}.derp.bak" ] && log "headscale DERP: ${cfg}.derp.bak keeps the config as it was before the first such rewrite"
        fi
    else
        warn "headscale DERP: could not rewrite the derp: block of ${cfg} — left as written"
    fi

    # 4. Firewall hand-off: the embedded server's STUN port, or no marker at all.
    local en port
    read -r en port <<<"$(headscale_derp_server_state "${cfg}")"
    mkdir -p "$(dirname "${HEADSCALE_DERP_STUN_MARKER}")"
    if [ "${en}" = "true" ] && [[ "${port}" =~ ^[0-9]{1,5}$ ]] && [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ]; then
        printf '%s\n' "${port}" > "${HEADSCALE_DERP_STUN_MARKER}"
        log "headscale DERP: embedded relay ON, STUN ${port}/udp handed to the node firewall"
    else
        rm -f "${HEADSCALE_DERP_STUN_MARKER}"
        if [ "${en}" = "true" ]; then
            warn "headscale DERP: embedded relay ON but stun_listen_addr has no usable port — the node firewall admits no STUN port"
        elif ! grep -qE '^  urls: \[.+\]|^    - https?://|^  paths: \[.+\]' "${cfg}"; then
            warn "headscale DERP: embedded relay OFF and no DERP map either — headscale will refuse to start (initial DERPMap is empty)"
        fi
    fi
}

# ── headscale TLS: the embedded relay needs an HTTPS server_url ─────────────────
# Tailscale clients always speak TLS to a DERP node, and headscale serves /derp on
# its own listener at the server_url host:port. With a plain http:// server_url the
# map still holds the embedded region and STUN answers, but the relay refuses every
# client ("tls: first record does not look like a TLS handshake", measured), so peers
# with no direct path between them get no relay at all. So:
#   * resolve_endpoint's DEFAULT is https://<LAN IP>:8080, and
#   * headscale TERMINATES TLS ITSELF on that listener (tls_cert_path/tls_key_path),
#     with a serving certificate from the MESH CA the KEYS stick carries
#     (certs/cluster-ca.{crt,key}, written by gen-keystores.sh for every pki stick).
#   * Every node trusts that CA the way it already trusts cluster-ca.crt:
#     provision_certs copies KEYS certs/*.crt into the system trust store, which is
#     the store tailscaled's Go TLS stack reads, for the control channel and for DERP.
# What serves TLS is read from the resolved server_url (provision_headscale_tls):
#   http://...                       plain HTTP as written (an explicit override):
#                                    the mesh works, the relay does not (warned).
#   https://<host>:<listen port>     headscale serves TLS itself (the default).
#   https://<host>[:<other port>]    a TLS FRONT in front of headscale (the published
#                                    facade, an operator's proxy): headscale stays
#                                    plain behind it, and the front must pass /derp.
# The certificate names every address this node can be dialled at: the server_url
# host, every address on its interfaces, loopback (the control node's own client logs
# in at https://127.0.0.1:<port>), its host names, the pki address from .nodes[], and
# its tailnet address once it has one (publish_cp_dns_record re-issues with it). It
# is issued on every provisioning run from the CA key on the stick (or the copy
# provision_certs left in /etc/ssl/keys), valid HEADSCALE_TLS_DAYS days. A stick with
# no CA key (an external CA kept off the stick) uses the headscale/tls.{crt,key}
# gen-provision-keys.sh issued for it when that names the server_url host. With
# neither, headscale stays on plain http at the same address and that is said loudly.
HEADSCALE_TLS_CERT="${HEADSCALE_TLS_CERT:-/var/lib/headscale/tls.crt}"
HEADSCALE_TLS_KEY="${HEADSCALE_TLS_KEY:-/var/lib/headscale/tls.key}"
HEADSCALE_TLS_DAYS="${HEADSCALE_TLS_DAYS:-825}"
HEADSCALE_TLS_INSTALLED_CA_CRT="${HEADSCALE_TLS_INSTALLED_CA_CRT:-/usr/local/share/ca-certificates/cluster-ca.crt}"
HEADSCALE_TLS_INSTALLED_CA_KEY="${HEADSCALE_TLS_INSTALLED_CA_KEY:-/etc/ssl/keys/cluster-ca.key}"

# headscale_url_parts <url> -> "<scheme> <host> <port>" (port empty when the URL names
# none; an IPv6 host without its brackets). rc 1 for anything else.
headscale_url_parts() {
    local hp
    [[ "$1" =~ ^(https?)://([^/?#@]+)(/[^[:space:]]*)?$ ]] || return 1
    local scheme="${BASH_REMATCH[1]}"; hp="${BASH_REMATCH[2]}"
    if [[ "${hp}" =~ ^\[([0-9A-Fa-f:.]+)\](:([0-9]{1,5}))?$ ]] \
       || [[ "${hp}" =~ ^([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)(:([0-9]{1,5}))?$ ]]; then
        local host="${BASH_REMATCH[1]}" port
        if [[ "${hp}" == \[* ]]; then port="${BASH_REMATCH[3]}"; else port="${BASH_REMATCH[4]}"; fi
        printf '%s %s %s\n' "${scheme}" "${host}" "${port}"
        return 0
    fi
    return 1
}

# headscale_listen_port <config> -> the port listen_addr names (8080 when unreadable).
headscale_listen_port() {
    local la port
    la="$(sed -n 's/^listen_addr:[[:space:]]*//p' "$1" 2>/dev/null | head -1 | tr -d "\"' ")"
    port="${la##*:}"
    [[ "${port}" =~ ^[0-9]{1,5}$ ]] || port=8080
    echo "${port}"
}

# headscale_tls_cert_path <config> -> the tls_cert_path value ("" when unset/empty).
headscale_tls_cert_path() {
    sed -n 's/^tls_cert_path:[[:space:]]*//p' "$1" 2>/dev/null | head -1 | sed -e 's/[[:space:]]#.*$//' | tr -d "\"' "
}

# headscale_tls_config_set <config> on|off — declares tls_cert_path/tls_key_path:
# on = this node's managed pair, off = empty (plain HTTP on the listener).
headscale_tls_config_set() {
    local cfg="$1" c="" k="" key val
    [ "$2" = on ] && { c="${HEADSCALE_TLS_CERT}"; k="${HEADSCALE_TLS_KEY}"; }
    [ -s "${cfg}" ] && [ -n "$(tail -c1 "${cfg}")" ] && echo >> "${cfg}"
    for key in tls_cert_path tls_key_path; do
        val="${c}"; [ "${key}" = tls_key_path ] && val="${k}"
        if grep -q "^${key}:" "${cfg}"; then
            sed -i "s|^${key}:.*|${key}: \"${val}\"|" "${cfg}"
        else
            printf '%s: "%s"\n' "${key}" "${val}" >> "${cfg}"
        fi
    done
}

# headscale_tls_san_line <name> -> "IP:<addr>" | "DNS:<name>" | nothing (not usable).
headscale_tls_san_line() {
    local h="$1"
    h="${h#[}"; h="${h%]}"
    if [[ "${h}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then echo "IP:${h}"
    elif [[ "${h}" == *:* ]] && [[ "${h}" =~ ^[0-9A-Fa-f:.]+$ ]]; then
        case "${h,,}" in fe80:*) return 0 ;; esac   # link-local needs a zone; no client dials it
        echo "IP:${h}"
    elif [[ "${h}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "${h}" =~ [A-Za-z] ]]; then
        echo "DNS:${h,,}"
    fi
}

# headscale_tls_sans <server_url host> -> the SAN list, one per line, deduplicated.
headscale_tls_sans() {
    local h n i
    {
        printf '%s\n' "$1" 127.0.0.1 ::1 localhost
        ip -o addr show 2>/dev/null | awk '{print $4}' | sed 's|/.*||'
        hostname 2>/dev/null; hostname -f 2>/dev/null
        command -v tailscale >/dev/null 2>&1 && tailscale ip 2>/dev/null
        for h in "$(jqm '.headscale.server_url // ""')" "$(jqm '.mesh.endpoint // ""')" \
                 "$(tr -d '[:space:]' < /etc/hugmesh/headscale-url 2>/dev/null)"; do
            headscale_url_parts "${h}" 2>/dev/null | awk '{print $2}'
        done
        n="$(jqm '.nodes // [] | length')"
        [[ "${n}" =~ ^[0-9]+$ ]] || n=0
        for ((i = 0; i < n; i++)); do
            [ "$(jqm ".nodes[$i].role")" = "pki" ] && { jqm ".nodes[$i].ip"; jqm ".nodes[$i].name"; }
        done
        # The stable control name on every transport: hugmesh-pki-discover checks for it on the
        # LAN too, where server_url is the LAN address.
        resolve_mesh_control_name 2>/dev/null
        sed -n 's/^CONTROL_NAME=//p' "${DISCOVERY_CONF:-/etc/hugmesh/discovery.conf}" 2>/dev/null | head -1
        # The in-cluster name of the selector-less headscale Service
        # (specs/cluster/manifests/headscale), so an in-cluster https client can verify it.
        printf '%s\n' headscale.hugmesh-pki.svc.cluster.local headscale.hugmesh-pki.svc
        printf '%s\n' "${HEADSCALE_TLS_EXTRA_SANS:-}" | tr ' ,' '\n\n'
    } 2>/dev/null | while IFS= read -r h; do
        [ -n "${h}" ] && [ "${h}" != "null" ] && headscale_tls_san_line "${h}"
    done | awk '!seen[$0]++'
}

# headscale_tls_ca_pair -> "<ca.crt> <ca.key>" of a matching mesh CA pair: the KEYS
# stick's, else the copies provision_certs installed. rc 1 when there is none.
headscale_tls_ca_pair() {
    local crt key a b
    for crt in "${BASE:-/nonexistent}/certs/cluster-ca.crt" "${HEADSCALE_TLS_INSTALLED_CA_CRT}"; do
        for key in "${BASE:-/nonexistent}/certs/cluster-ca.key" "${HEADSCALE_TLS_INSTALLED_CA_KEY}"; do
            [ -f "${crt}" ] && [ -s "${crt}" ] && [ -f "${key}" ] && [ -s "${key}" ] || continue
            # The PEM public keys themselves, not a digest of them: a digest of two
            # failed extractions is the digest of nothing, and those match.
            a="$(openssl x509 -in "${crt}" -noout -pubkey 2>/dev/null)"
            b="$(openssl pkey -in "${key}" -pubout 2>/dev/null)"
            if [[ "${a}" == *"BEGIN PUBLIC KEY"* ]] && [ "${a}" = "${b}" ]; then
                echo "${crt} ${key}"; return 0
            fi
            # stderr: this function's stdout is the pair its caller captures.
            [ "${crt%/*}" = "${key%/*}" ] && warn "headscale TLS: ${key} is not the key of ${crt} — not used" >&2
        done
    done
    return 1
}

# headscale_tls_covers <cert> <host> — rc 0 when <cert> is in date and names <host>.
headscale_tls_covers() {
    local out
    openssl x509 -in "$1" -noout -checkend 86400 >/dev/null 2>&1 || return 1
    if [[ "$2" =~ ^[0-9.]+$ ]] || [[ "$2" == *:* ]]; then
        out="$(openssl x509 -in "$1" -noout -checkip "$2" 2>/dev/null)"
    else
        out="$(openssl x509 -in "$1" -noout -checkhost "$2" 2>/dev/null)"
    fi
    case "${out}" in *" does match certificate"*) return 0 ;; esac
    return 1
}

# headscale_tls_issue <server_url host> — issue the serving certificate from the mesh
# CA into HEADSCALE_TLS_CERT/KEY (leaf + CA, key 0600). rc 1 = no CA pair / failed.
headscale_tls_issue() {
    local pair crt key d san
    pair="$(headscale_tls_ca_pair)" || return 1
    read -r crt key <<<"${pair}"
    d="$(mktemp -d)" || return 1
    headscale_tls_sans "$1" > "${d}/sans"
    san="$(paste -sd, "${d}/sans")"
    printf 'subjectAltName=%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n' \
        "${san}" > "${d}/ext"
    if ( umask 077
         openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -keyout "${d}/tls.key" \
             -out "${d}/tls.csr" -subj "/CN=$(printf '%s' "$1" | tr -cd 'A-Za-z0-9.:-')" \
         && openssl x509 -req -in "${d}/tls.csr" -CA "${crt}" -CAkey "${key}" -set_serial "0x$(openssl rand -hex 16)" \
             -days "${HEADSCALE_TLS_DAYS}" -sha384 -extfile "${d}/ext" -out "${d}/leaf.crt" \
         && openssl x509 -in "${crt}" -out "${d}/ca.pem" ) >/dev/null 2>&1; then
        mkdir -p "$(dirname "${HEADSCALE_TLS_CERT}")" "$(dirname "${HEADSCALE_TLS_KEY}")"
        cat "${d}/leaf.crt" "${d}/ca.pem" > "${HEADSCALE_TLS_CERT}.tmp" && chmod 0644 "${HEADSCALE_TLS_CERT}.tmp"
        cp "${d}/tls.key" "${HEADSCALE_TLS_KEY}.tmp" && chmod 0600 "${HEADSCALE_TLS_KEY}.tmp"
        mv -f "${HEADSCALE_TLS_KEY}.tmp" "${HEADSCALE_TLS_KEY}" && mv -f "${HEADSCALE_TLS_CERT}.tmp" "${HEADSCALE_TLS_CERT}"
        log "headscale TLS: serving certificate issued from the mesh CA (${crt}), valid ${HEADSCALE_TLS_DAYS} days, for ${san}"
        rm -rf "${d}"
        return 0
    fi
    rm -rf "${d}"
    warn "headscale TLS: issuing the serving certificate from ${crt} failed"
    return 1
}

# headscale_tls_material <server_url host> — make HEADSCALE_TLS_CERT/KEY a pair that
# names <host>: issue it from the mesh CA, else take the stick's pre-issued
# headscale/tls.{crt,key}, else keep a pair an earlier run left. rc 1 = none.
headscale_tls_material() {
    headscale_tls_issue "$1" && return 0
    local pc="${BASE:-/nonexistent}/headscale/tls.crt" pk="${BASE:-/nonexistent}/headscale/tls.key"
    if [ -s "${pc}" ] && [ -s "${pk}" ]; then
        if headscale_tls_covers "${pc}" "$1"; then
            mkdir -p "$(dirname "${HEADSCALE_TLS_CERT}")"
            cp -f "${pc}" "${HEADSCALE_TLS_CERT}" && chmod 0644 "${HEADSCALE_TLS_CERT}" \
                && cp -f "${pk}" "${HEADSCALE_TLS_KEY}" && chmod 0600 "${HEADSCALE_TLS_KEY}" \
                && { log "headscale TLS: using the KEYS stick's pre-issued headscale/tls.crt (it names ${1})"; return 0; }
        else
            warn "headscale TLS: the KEYS stick's headscale/tls.crt does not name ${1} (or is out of date) — not used"
        fi
    fi
    if [ -s "${HEADSCALE_TLS_CERT}" ] && [ -s "${HEADSCALE_TLS_KEY}" ] && headscale_tls_covers "${HEADSCALE_TLS_CERT}" "$1"; then
        log "headscale TLS: keeping the serving certificate an earlier run issued (it names ${1})"
        return 0
    fi
    return 1
}

# mesh_control_tls_passthrough <host> <port> — true when <host>:<port> is this node's
# mesh control name and port with mesh control over Tor active: the relay in front of
# headscale is a TCP passthrough (socat), not a TLS terminator.
mesh_control_tls_passthrough() {
    mesh_control_active 2>/dev/null || return 1
    [ "$1" = "$(resolve_mesh_control_name 2>/dev/null)" ] && [ "$2" = "$(resolve_mesh_control_port 2>/dev/null)" ]
}

# provision_headscale_tls <config> <server_url> — decide who serves TLS for
# <server_url> (see the header), make it so in <config>, and set HEADSCALE_SERVED_URL
# to the URL headscale will actually answer at (https -> http only when no
# certificate can be had).
provision_headscale_tls() {
    local cfg="$1" url="$2" parts scheme host port lport cur hp
    HEADSCALE_SERVED_URL="${url}"
    lport="$(headscale_listen_port "${cfg}")"
    cur="$(headscale_tls_cert_path "${cfg}")"
    if [ -n "${cur}" ] && [ "${cur}" != "${HEADSCALE_TLS_CERT}" ]; then
        log "headscale TLS: ${cfg} names its own certificate (${cur}) — left as written"
        return 0
    fi
    if grep -Eq "^tls_letsencrypt_hostname:[[:space:]]*[\"']?[A-Za-z0-9]" "${cfg}"; then
        log "headscale TLS: ${cfg} uses Let's Encrypt (tls_letsencrypt_hostname) — left as written"
        return 0
    fi
    if ! parts="$(headscale_url_parts "${url}")"; then
        warn "headscale TLS: server_url '${url}' is not scheme://host[:port] — headscale stays on plain HTTP"
        headscale_tls_config_set "${cfg}" off
        return 0
    fi
    read -r scheme host port <<<"${parts}"
    if [ "${scheme}" = http ]; then
        headscale_tls_config_set "${cfg}" off
        warn "headscale TLS: server_url ${url} is plain http (an explicit override) — nodes join, but the embedded DERP relay is NOT usable over it (clients speak TLS to DERP), so peers with no direct path get no relay. Drop the override (the default is https://<LAN IP>:${lport}) or front headscale with TLS (docs/HEADSCALE-DERP.md)"
        return 0
    fi
    # Mesh control over Tor: the URL's port (7443) is the node-local relay's, which
    # passes TLS through UNREAD to headscale's own listener — so headscale serves the
    # TLS itself, exactly as when the ports match. Any other mismatch is a TLS front.
    if [ "${port:-443}" != "${lport}" ] && ! mesh_control_tls_passthrough "${host}" "${port}"; then
        headscale_tls_config_set "${cfg}" off
        log "headscale TLS: server_url ${url} names a TLS front (port ${port:-443}; headscale listens on ${lport}) — headscale stays plain HTTP behind it, and that front must pass /derp with its Upgrade header for the relay to work (docs/HEADSCALE-DERP.md)"
        return 0
    fi
    if headscale_tls_material "${host}"; then
        headscale_tls_config_set "${cfg}" on
        log "headscale TLS: headscale serves HTTPS itself on :${lport} (${HEADSCALE_TLS_CERT}); the embedded DERP relay rides it"
        return 0
    fi
    headscale_tls_config_set "${cfg}" off
    hp="${host}"; [[ "${host}" == *:* ]] && hp="[${host}]"
    HEADSCALE_SERVED_URL="http://${hp}:${lport}"
    warn "headscale TLS: NO serving certificate for ${host} (the KEYS stick carries no mesh CA key, certs/cluster-ca.key, and no pre-issued headscale/tls.crt naming it) — headscale serves PLAIN HTTP at ${HEADSCALE_SERVED_URL}: nodes whose login server is that http:// URL join, nodes given https:// do NOT, and the embedded DERP relay is NOT usable (peers with no direct path get no relay)"
    return 0
}

# headscale_tls_cover_address <addr> — on a node whose headscale serves this node's
# managed certificate, re-issue it when it does not name <addr> yet (the tailnet
# address, known only after the control node's own `tailscale up`). rc 0 = it names it
# now (or TLS is not ours to manage); the caller restarts headscale anyway.
headscale_tls_cover_address() {
    local cfg="${HEADSCALE_CONFIG:-/etc/headscale/config.yaml}" host
    [ "$(headscale_tls_cert_path "${cfg}")" = "${HEADSCALE_TLS_CERT}" ] || return 0
    headscale_tls_covers "${HEADSCALE_TLS_CERT}" "$1" && return 0
    host="$(sed -n 's/^server_url:[[:space:]]*//p' "${cfg}" | head -1 | tr -d "\"' ")"
    host="$(headscale_url_parts "${host}" 2>/dev/null | awk '{print $2}')"
    HEADSCALE_TLS_EXTRA_SANS="$1" headscale_tls_issue "${host:-$1}" || return 1
    chown headscale:headscale "${HEADSCALE_TLS_CERT}" "${HEADSCALE_TLS_KEY}" 2>/dev/null || true
    return 0
}

# provision_headscale_config <config> — the config-stage of provision_headscale:
# server_url (resolve_endpoint; https by default), who serves TLS for it, the MagicDNS
# base domain, and the DERP block. Run on the live config BEFORE headscale starts.
provision_headscale_config() {
    local cfg="$1" endpoint dnsdom
    [ -f "${cfg}" ] || return 0
    endpoint="$(resolve_endpoint)"
    if [ -n "${endpoint}" ]; then
        provision_headscale_tls "${cfg}" "${endpoint}"
        endpoint="${HEADSCALE_SERVED_URL:-${endpoint}}"
        # Escape sed replacement metacharacters in the URL.
        local esc; esc="$(printf '%s' "${endpoint}" | sed -e 's/[&|\\/]/\\&/g')"
        sed -i "s|^server_url:.*|server_url: ${esc}|" "${cfg}"
        log "headscale server_url set to ${endpoint}"
    else
        warn "Could not resolve a mesh endpoint (no config + no LAN IP) — keeping baked server_url"
    fi
    # Overridable MagicDNS base domain.
    dnsdom="$(resolve_magic_dns_domain)"
    if [ -n "${dnsdom}" ]; then
        # dnsdom (.mesh.magic_dns_domain) is interpolated into a '|'-delimited sed
        # writing MagicDNS base_domain. Validate fail-closed as a hostname (rejects
        # the sed metachars '| & \' and newlines) then escape, so a malformed manifest
        # value cannot corrupt or inject config.yaml.
        if [[ "${dnsdom}" =~ ^[a-z0-9.-]+$ ]]; then
            local dnsdom_esc; dnsdom_esc="$(printf '%s' "${dnsdom}" | sed -e 's/[&|\\/]/\\&/g')"
            sed -i "s|^\(\s*\)base_domain:.*|\1base_domain: ${dnsdom_esc}|" "${cfg}"
            log "headscale MagicDNS base_domain set to ${dnsdom}"
        else
            warn "headscale MagicDNS base_domain '${dnsdom}' is not a valid hostname ([a-z0-9.-]) — leaving baked default"
        fi
    fi
    # Embedded DERP region name + public-map opt-in + STUN firewall hand-off.
    provision_headscale_derp "${cfg}"
}

# ── provision_mesh_control: the node side of mesh control over Tor (OPT-IN) ─────
# Runs before provision_headscale/provision_tailscale (main). Nothing at all happens
# on lan except removing what an earlier run of this step left behind. Otherwise:
#   * /etc/hosts: <control_name> -> 127.77.0.1 (one managed line);
#   * tailscaled: a managed block in /etc/conf.d/tailscaled exporting
#     TS_FORCE_NOISE_443=true and TS_NO_LOGS_NO_SUPPORT=true, and NO proxy variable.
#     Measured on the pinned 1.78.1 (no network, 30 s): without the knob tailscaled made
#     25 log.tailscale.io attempts and 24 bootstrap-DNS dials to Tailscale's public DERP
#     IPs; with TS_NO_LOGS_NO_SUPPORT=true, 0 and 0 — the same as --no-logs-no-support
#     (the flag only sets this knob). On a node with a default route those would leave
#     outside Tor. PR #965 turns log upload off for every node in the init script; this
#     block is the Tor-mode guarantee that does not wait for it;
#   * Tor: /etc/hugmesh/tor/mesh-control for hugmesh-tor-reconcile ("control <port>
#     <headscale port>" on the pki, "client" on a worker); where the tor optional
#     service was not selected at build time, mesh-control-only too, so this node
#     publishes no onion of its own; the reconcile + tor are linked and the reconcile
#     run now;
#   * the relay (hugmesh-mesh-control-relay) on EVERY node, listening on
#     127.77.0.1:<control port>: on a worker it goes to the pki on the LAN or the control
#     onion (+ the keeper); on the pki it forwards to headscale's own TLS listener
#     (TRANSPORT=local, no keeper) — the URL's port is not headscale's (see above);
#   * the pki: the control onion key from the pki stick (headscale/control-onion/)
#     into /var/lib/tor/hugmesh-control, 0700/0600 tor:tor, refused when its hostname
#     is not the .mesh.control_onion every worker stick carries. headscale runs WITHOUT
#     OIDC in a Tor mode (mesh_control_oidc_off): first sign-in is the pre-auth keys.
MESH_CONTROL_HOSTS_TAG="# hugmesh-mesh-control"
MESH_CONTROL_DIR="${MESH_CONTROL_DIR:-/etc/hugmesh/mesh-control}"
MESH_CONTROL_TOR_MARKER="${MESH_CONTROL_TOR_MARKER:-/etc/hugmesh/tor/mesh-control}"
MESH_CONTROL_TOR_ONLY="${MESH_CONTROL_TOR_ONLY:-/etc/hugmesh/tor/mesh-control-only}"
MESH_CONTROL_HS_DIR="${MESH_CONTROL_HS_DIR:-/var/lib/tor/hugmesh-control}"
MESH_CONTROL_TS_CONF="${MESH_CONTROL_TS_CONF:-/etc/conf.d/tailscaled}"
MESH_CONTROL_HOSTS="${MESH_CONTROL_HOSTS:-/etc/hosts}"
MESH_CONTROL_RUNLEVEL="${MESH_CONTROL_RUNLEVEL:-/etc/runlevels/default}"
MESH_CONTROL_TOR_CRON="${MESH_CONTROL_TOR_CRON:-/etc/cron.d/hugmesh-tor-reconcile}"

mesh_control_hosts_line() {  # <name|""> — (re)write the one managed /etc/hosts line
    local tmp
    tmp="$(mktemp)" || return 1
    grep -v -F "${MESH_CONTROL_HOSTS_TAG}" "${MESH_CONTROL_HOSTS}" > "${tmp}" 2>/dev/null || true
    [ -n "$1" ] && printf '%s %s %s\n' "${MESH_CONTROL_LOOPBACK}" "$1" "${MESH_CONTROL_HOSTS_TAG}" >> "${tmp}"
    cat "${tmp}" > "${MESH_CONTROL_HOSTS}"; rm -f "${tmp}"
}

mesh_control_tailscaled_env() {  # on|closed|off — the managed block in /etc/conf.d/tailscaled
    # on: the Tor path runs here. closed: Tor only cannot run here (fail closed) — the
    # same no-upload variables, but no rc_need on a relay that is not configured, so an
    # operator's explicit login server can still start tailscaled.
    local tmp
    mkdir -p "$(dirname "${MESH_CONTROL_TS_CONF}")"
    tmp="$(mktemp)" || return 1
    sed '/^# >>> hugmesh-mesh-control/,/^# <<< hugmesh-mesh-control/d' "${MESH_CONTROL_TS_CONF}" > "${tmp}" 2>/dev/null || true
    if [ "$1" = on ] || [ "$1" = closed ]; then
        cat >> "${tmp}" <<'EOT'
# >>> hugmesh-mesh-control (keys-provision; docs/MESH-CONTROL-OVER-TOR.md)
# Noise over the TLS port only: the control URL's port is the node-local relay. No
# proxy variable here, ever (an HTTPS_PROXY leaks the onion name to DNS).
export TS_FORCE_NOISE_443=true
# No log upload to log.tailscale.io and no bootstrap-DNS dials to Tailscale's public
# DERP addresses (the --no-logs-no-support knob): neither would go through Tor.
export TS_NO_LOGS_NO_SUPPORT=true
EOT
        [ "$1" = on ] && cat >> "${tmp}" <<'EOT'
# tailscaled only with the relay listening: when nothing answers on the control port,
# tailscaled 1.78.1 falls back to bootstrap DNS for the control NAME over the clearnet,
# whatever the knob above says (measured; docs/MESH-CONTROL-OVER-TOR.md "Privacy").
rc_need="hugmesh-mesh-control-relay"
EOT
        echo "# <<< hugmesh-mesh-control" >> "${tmp}"
    fi
    if [ -s "${tmp}" ]; then cat "${tmp}" > "${MESH_CONTROL_TS_CONF}"; else rm -f "${MESH_CONTROL_TS_CONF}"; fi
    rm -f "${tmp}"
}

# mesh_control_off — undo what provision_mesh_control set up, and nothing else: on a
# node that never ran a Tor transport every branch below is a no-op. The relay and
# keeper are stopped and unlinked. Tor itself is unlinked only where this step linked
# it, which the mesh-control-only marker records (the tor optional service was not
# selected): left running, hugmesh-tor-reconcile would find no mesh-control marker,
# drop into its full mode and publish this node's own fe-gateway onion, which nobody
# chose. Where the tor optional service runs Tor anyway, the reconcile is re-run so the
# ControlSocket and the control onion leave the torrc.
mesh_control_off() {
    local had_marker=false svc
    grep -q -F "${MESH_CONTROL_HOSTS_TAG}" "${MESH_CONTROL_HOSTS}" 2>/dev/null && mesh_control_hosts_line ""
    [ -f "${MESH_CONTROL_TS_CONF}" ] && mesh_control_tailscaled_env off
    [ -e "${MESH_CONTROL_TOR_MARKER}" ] && had_marker=true
    rm -f "${MESH_CONTROL_TOR_MARKER}" "${MESH_CONTROL_DIR}/relay.conf" 2>/dev/null || true
    for svc in hugmesh-mesh-control-keeper hugmesh-mesh-control-relay; do
        if [ -e "${MESH_CONTROL_RUNLEVEL}/${svc}" ]; then
            rc-service "${svc}" stop 2>/dev/null || true
            rc-update del "${svc}" default 2>/dev/null || true
        fi
    done
    if [ -e "${MESH_CONTROL_TOR_ONLY}" ]; then
        rc-service tor stop 2>/dev/null || true
        rc-update del tor default 2>/dev/null || true
        rc-update del hugmesh-tor-reconcile default 2>/dev/null || true
        rm -f "${MESH_CONTROL_TOR_CRON}" 2>/dev/null || true
        # Last: while it exists, a reconcile run that slips in publishes no onion.
        rm -f "${MESH_CONTROL_TOR_ONLY}" 2>/dev/null || true
        log "mesh control: off — tor ran here for the control plane only; it is stopped and unlinked"
    elif ${had_marker}; then
        have hugmesh-tor-reconcile && hugmesh-tor-reconcile </dev/null >/dev/null 2>&1 \
            || warn "mesh control: off, but hugmesh-tor-reconcile failed (see /var/log/hugmesh-tor-reconcile.log)"
    fi
    return 0
}

# mesh_control_oidc_off <live headscale config> — on the pki in a Tor mode, remove the
# top-level oidc: block, so headscale runs with pre-auth-key (and CLI) registration
# only. Operator decision 2026-11-11: first sign-in via the sticks' pre-auth keys, no
# OIDC over the onion. It could not work through the control name anyway: headscale
# builds its redirect URI from server_url (https://<control name>:<port>/oidc/callback),
# which Casdoor's init job does not register and which only provisioned nodes resolve.
# Called by provision_headscale AFTER the KEYS config was installed (the baked config
# carries no oidc block). lan: nothing changes.
mesh_control_oidc_off() {
    local cfg="$1" tmp
    mesh_control_active 2>/dev/null || return 0
    [ "$(jqm '.headscale.enabled // false')" = "true" ] || return 0
    grep -q '^oidc:' "${cfg}" 2>/dev/null || return 0
    tmp="$(mktemp)" || return 0
    awk 'skip && /^[^[:space:]#]/ {skip=0} /^oidc:/ {skip=1; next} !skip' "${cfg}" > "${tmp}" \
        && cat "${tmp}" > "${cfg}"
    rm -f "${tmp}"
    log "mesh control: headscale runs WITHOUT OIDC in a Tor mode (oidc: removed from ${cfg}); nodes join with the KEYS sticks' pre-auth keys"
    return 0
}

provision_mesh_control() {
    if ! mesh_control_active; then
        mesh_control_off
        if mesh_control_blocked; then
            # Fail closed: keep tailscaled's no-log-upload block (nothing may leave
            # outside Tor), configure nothing else; provision_tailscale dials nothing.
            mesh_control_tailscaled_env closed
            warn "mesh control: Tor only, and the Tor path cannot run on this node — nothing is configured, and this node will not dial any other control path"
        fi
        return 0
    fi
    local t name onion port is_pki=false svc_port="${MESH_CONTROL_SERVICE_PORT}"
    t="$(resolve_mesh_control_transport)"; name="$(resolve_mesh_control_name)"
    onion="$(resolve_mesh_control_onion)"; port="$(resolve_mesh_control_port)"
    [ "$(jqm '.headscale.enabled // false')" = "true" ] && is_pki=true
    log "mesh control over Tor: transport ${t}, name ${name}, port ${port}, $(${is_pki} && echo 'control node' || echo worker)"

    mesh_control_hosts_line "${name}"
    mesh_control_tailscaled_env on

    # Tor: a client everywhere, the control onion on the pki.
    mkdir -p "$(dirname "${MESH_CONTROL_TOR_MARKER}")" "${MESH_CONTROL_DIR}"
    if [ ! -e "${MESH_CONTROL_RUNLEVEL}/hugmesh-tor-reconcile" ]; then
        : > "${MESH_CONTROL_TOR_ONLY}"
        log "mesh control: the tor optional service is not selected here — Tor runs for the control plane only (no onion of this node's own)"
    fi
    if ${is_pki}; then
        local src="${BASE}/headscale/control-onion" f got
        # headscale's own listener, as the KEYS config names it (default 8080).
        [ -f "${BASE}/headscale/config.yaml" ] && svc_port="$(headscale_listen_port "${BASE}/headscale/config.yaml")"
        if [ -s "${src}/hs_ed25519_secret_key" ] && [ -s "${src}/hostname" ]; then
            got="$(tr -d '[:space:]' < "${src}/hostname")"
            if [ "${got}" != "${onion}" ]; then
                warn "mesh control: the pki stick's control onion key is for $(mesh_control_onion_short "${got}"), but the sticks say $(mesh_control_onion_short "${onion}") — NOT installed (workers would dial an onion nobody publishes); re-make the sticks from one --mesh-control-onion-dir"
            else
                mkdir -p "${MESH_CONTROL_HS_DIR}"
                for f in hs_ed25519_secret_key hs_ed25519_public_key hostname; do
                    [ -f "${src}/${f}" ] && install -m 0600 "${src}/${f}" "${MESH_CONTROL_HS_DIR}/${f}"
                done
                chown -R tor:tor "${MESH_CONTROL_HS_DIR}" 2>/dev/null || true
                chmod 0700 "${MESH_CONTROL_HS_DIR}"
                log "mesh control: control onion $(mesh_control_onion_short "${onion}") installed (key from the pki stick, 0600 tor:tor)"
            fi
        else
            warn "mesh control: no headscale/control-onion/ on the pki stick — the control onion is NOT published; workers reach this node over the LAN only"
        fi
        # Publish the control onion only from the key the sticks name: with no key in
        # place tor would mint a random one and publish headscale at an address no
        # worker knows. A key installed by an earlier run (and matching) still counts.
        if [ -s "${MESH_CONTROL_HS_DIR}/hs_ed25519_secret_key" ] \
           && [ "$(tr -d '[:space:]' < "${MESH_CONTROL_HS_DIR}/hostname" 2>/dev/null)" = "${onion}" ]; then
            printf 'control %s %s\n' "${port}" "${svc_port}" > "${MESH_CONTROL_TOR_MARKER}"
        else
            printf 'client\n' > "${MESH_CONTROL_TOR_MARKER}"
        fi
        # The URL's port -> headscale's own TLS listener (TLS passes through untouched).
        {
            echo "# Written by keys-provision (provision_mesh_control). hugmesh-mesh-control-relay"
            echo "# parses it; every value is shape-checked there."
            echo "TRANSPORT=local"
            echo "LISTEN=${MESH_CONTROL_LOOPBACK}:${port}"
            echo "LAN=127.0.0.1:${svc_port}"
        } > "${MESH_CONTROL_DIR}/relay.conf"
    else
        local lan_ip="" lan=""
        if [ "${t}" = "lan+onion" ]; then
            lan_ip="$(resolve_pki_lan_ip)"
            [ -n "${lan_ip}" ] && lan="${lan_ip}:${svc_port}"
            [ -n "${lan}" ] || warn "mesh control: lan+onion but no .mesh.pki_lan_ip on this stick — the relay uses the onion only"
        fi
        {
            echo "# Written by keys-provision (provision_mesh_control). hugmesh-mesh-control-relay"
            echo "# parses it; every value is shape-checked there."
            echo "TRANSPORT=${t}"
            echo "LISTEN=${MESH_CONTROL_LOOPBACK}:${port}"
            echo "LAN=${lan}"
            echo "ONION=${onion}:${port}"
        } > "${MESH_CONTROL_DIR}/relay.conf"
        printf 'client\n' > "${MESH_CONTROL_TOR_MARKER}"
    fi
    # Root-only: the onion address is not a secret, but every readable copy widens who
    # can reach the control onion (docs/MESH-CONTROL-OVER-TOR.md).
    chmod 0600 "${MESH_CONTROL_DIR}/relay.conf"

    # Tor itself: the reconcile renders the torrc from the markers and starts tor.
    if [ ! -e "${MESH_CONTROL_RUNLEVEL}/hugmesh-tor-reconcile" ]; then
        rc-update add hugmesh-tor-reconcile default 2>/dev/null || true
        rc-update add tor default 2>/dev/null || true
        [ -f /etc/hugmesh/registry/cron-tor-reconcile ] \
            && cp -f /etc/hugmesh/registry/cron-tor-reconcile "${MESH_CONTROL_TOR_CRON}"
    fi
    have hugmesh-tor-reconcile && hugmesh-tor-reconcile </dev/null >/dev/null 2>&1 \
        || warn "mesh control: hugmesh-tor-reconcile failed (see /var/log/hugmesh-tor-reconcile.log)"
    if ${is_pki} && [ -s "${MESH_CONTROL_HS_DIR}/hostname" ] \
       && [ "$(tr -d '[:space:]' < "${MESH_CONTROL_HS_DIR}/hostname")" != "${onion}" ]; then
        warn "mesh control: tor publishes $(mesh_control_onion_short "$(tr -d '[:space:]' < "${MESH_CONTROL_HS_DIR}/hostname")") but the sticks say $(mesh_control_onion_short "${onion}")"
    fi

    local svc svcs=(hugmesh-mesh-control-relay)
    ${is_pki} || svcs+=(hugmesh-mesh-control-keeper)
    for svc in "${svcs[@]}"; do
        rc-update add "${svc}" default 2>/dev/null || true
        rc-service "${svc}" start 2>/dev/null || warn "mesh control: ${svc} did not start"
    done
    return 0
}

# headscale refuses to start when its config names an OIDC client secret file that is not
# there, and then no node can join the private network at all. Without the secret nobody can
# sign in anyway, so the oidc block is switched off (joining takes an auth key) and said so.
headscale_oidc_needs_secret() { # CONFIG
    local path
    path="$(sed -n '/^oidc:/,/^[^[:space:]#]/s/^[[:space:]]\{1,\}client_secret_path:[[:space:]]*//p' "$1" 2>/dev/null | head -1 | sed -e 's/[[:space:]]#.*$//' | tr -d "\"' ")"
    [ -n "${path}" ] && [ ! -s "${path}" ] || return 0
    sed -i '/^oidc:/,/^[^[:space:]#]/{/^oidc:/s/^/# off, no client secret: /;/^[[:space:]]\{1,\}[^[:space:]#]/s/^/#/}' "$1"
    warn "headscale: no sign-in secret (${path}) on this stick, so nodes cannot join by signing in, only with an auth key. Run gen-cluster-secrets.sh before gen-provision-keys.sh to include it"
}

provision_headscale() {
    have headscale || { log "headscale not installed — skipping"; return 0; }
    local enabled
    enabled="$(jqm '.headscale.enabled // false')"
    if [ "${enabled}" != "true" ]; then
        log "headscale disabled in manifest — removing from runlevel"
        rm -f "${HEADSCALE_DERP_STUN_MARKER}" "${HEADSCALE_REFUSED_MARK:-/run/hugmesh/headscale.refused}" 2>/dev/null || true
        rc-update del headscale default 2>/dev/null || true
        rc-service headscale stop 2>/dev/null || true
        rm -f "${HEADSCALE_LAN_CONTROL_MARKER}" 2>/dev/null || true
        return 0
    fi

    getent group  headscale >/dev/null || groupadd -r headscale
    getent passwd headscale >/dev/null || \
        useradd -r -g headscale -d /var/lib/headscale -s /sbin/nologin headscale
    mkdir -p /etc/headscale /var/lib/headscale /run/headscale

    # Config + key material
    local cfg
    cfg="$(jqm '.headscale.config_file // "headscale/config.yaml"')"
    [ -f "${BASE}/${cfg}" ] && cp -f "${BASE}/${cfg}" /etc/headscale/config.yaml \
        && log "Installed headscale config from ${cfg}"
    if [ -d "${BASE}/headscale" ]; then
        cp -f "${BASE}/headscale/"*.key       /var/lib/headscale/ 2>/dev/null || true
        cp -f "${BASE}/headscale/"acl*        /etc/headscale/     2>/dev/null || true
        cp -f "${BASE}/headscale/"*.hujson    /etc/headscale/     2>/dev/null || true
        cp -f "${BASE}/headscale/"derp*.yaml  /etc/headscale/     2>/dev/null || true
        # OIDC app client-secret — EXPLICIT copy, not folded into the *.key glob
        # above: config.yaml's client_secret_path is literally
        # /var/lib/headscale/oidc_client_secret (no .key suffix), staged by
        # gen-provision-keys.sh's provision_headscale_oidc_secret(). Flagged
        # 2026-07-09 (PR #292), fixed 2026-07-10: the *.key glob would only ever
        # have matched a file already named to include ".key", which still
        # wouldn't byte-match this path — an explicit copy sidesteps the
        # glob/path mismatch entirely rather than relying on a naming trick.
        [ -f "${BASE}/headscale/oidc_client_secret" ] && \
            cp -f "${BASE}/headscale/oidc_client_secret" /var/lib/headscale/oidc_client_secret \
            && chmod 600 /var/lib/headscale/oidc_client_secret \
            && log "Installed headscale OIDC client-secret"
    fi
    headscale_oidc_needs_secret /etc/headscale/config.yaml
    # ── Layer-A BOOTSTRAP policy (device-license registry) ────────────────────
    # During the bootstrap window — BEFORE the BFF /export exists / is reachable —
    # apply the MINIMAL baked bootstrap policy (tagOwners + autoApprovers + the
    # KEPT 10.244/10.96 data-plane rule + a single conservative @@TS_SSH_USER@@
    # ssh rule, and NO any-to-any tag:hugmesh->tag:hugmesh:* hole). The
    # FIRST verified Layer-A sync (gen-headscale-policy.sh, enabled by
    # provision_headscale_policy_sync) WHOLESALE re-renders /etc/headscale/
    # policy.hujson and re-applies it, replacing this bootstrap policy with the
    # generated default-deny per-edge ssh block. A USB-supplied policy.hujson
    # override still wins (operator escape hatch). If neither the bootstrap file
    # nor a USB/baked policy.hujson exists, the deny-all policy is staged below.
    if [ ! -f "${BASE}/headscale/policy.hujson" ] && [ -f /etc/headscale/policy.bootstrap.hujson ]; then
        cp -f /etc/headscale/policy.bootstrap.hujson /etc/headscale/policy.hujson \
            && log "headscale: staged Layer-A BOOTSTRAP policy (no any-to-any :22 rule; replaced by first verified Layer-A sync)" \
            || warn "headscale: failed to stage bootstrap policy — using whatever policy.hujson is present"
    fi
    # Fleet ACL source: prefer a USB-supplied policy.hujson, else the baked-in
    # /etc/headscale/policy.hujson (now the bootstrap policy on a clean image).
    local policy_file=""
    if   [ -f "${BASE}/headscale/policy.hujson" ]; then policy_file=/etc/headscale/policy.hujson
    elif [ -f /etc/headscale/policy.hujson ];      then policy_file=/etc/headscale/policy.hujson
    fi
    # Tailscale SSH may be granted to tag:superadmin only (headscale_guard_ssh_sources).
    # Checked BEFORE the owner check below, on the policy and on the bootstrap that
    # check falls back on, so whichever of them ends up loaded names no member source.
    if [ -n "${policy_file}" ]; then
        headscale_guard_ssh_sources /etc/headscale/policy.hujson /etc/headscale/policy.bootstrap.hujson || true
    fi
    # A policy that gives a SECURITY tag an owner lets every pre-auth key holder
    # claim that tag (see headscale_policy_owned_security_tags). A USB override (or a
    # stale baked file) that does so, or that cannot be read to check, is NOT loaded
    # as is: the baked bootstrap policy is staged in its place. Only when there is no
    # clean bootstrap to fall back on is the file itself narrowed (those owners
    # emptied under every spelling headscale reads, comments lost), and the narrowed
    # file must pass the same check before it replaces the original. Every other
    # outcome FAILS CLOSED: a policy that could not be narrowed, one that could not be
    # read, and no policy at all are each replaced by the deny-all policy
    # (headscale_deny_all_policy), and first-boot health is marked UNPROTECTED.
    local policy_fail=""
    if [ -n "${policy_file}" ]; then
        local owned_sec="" sec_readable=1
        owned_sec="$(headscale_policy_owned_security_tags "${policy_file}")" || sec_readable=0
        if [ "${sec_readable}" = 0 ] || [ -n "${owned_sec}" ]; then
            if [ "${sec_readable}" = 0 ]; then
                warn "headscale: ${policy_file} could not be parsed to check its security-tag owners — not loading it as is"
            else
                warn "headscale: ${policy_file} gives an owner to security tag(s): $(printf '%s' "${owned_sec}" | tr '\n' ' ')— any pre-auth key holder could claim them; not loading it as is"
            fi
            local boot_sec=""
            if [ -f /etc/headscale/policy.bootstrap.hujson ] \
               && boot_sec="$(headscale_policy_owned_security_tags /etc/headscale/policy.bootstrap.hujson)" \
               && [ -z "${boot_sec}" ] \
               && cp -f /etc/headscale/policy.bootstrap.hujson /etc/headscale/policy.hujson; then
                warn "headscale: staged the baked BOOTSTRAP policy instead — fix the KEYS headscale/policy.hujson (security tags take an empty owner list)"
            elif [ "${sec_readable}" = 1 ]; then
                local narrowed="/etc/headscale/policy.hujson.narrowed.$$" narrowed_sec=""
                if sed -e 's#//.*$##' "${policy_file}" | jq '
                        with_entries(
                            if (.key | ascii_downcase) == "tagowners" and (.value | type) == "object" then
                                .value |= with_entries(
                                    if (.key | test("^tag:(superadmin$|mesh_|dev_|dom_)")) then .value = [] else . end)
                            else . end)' \
                        > "${narrowed}" 2>/dev/null \
                   && narrowed_sec="$(headscale_policy_owned_security_tags "${narrowed}")" \
                   && [ -z "${narrowed_sec}" ] \
                   && mv -f "${narrowed}" /etc/headscale/policy.hujson; then
                    warn "headscale: no clean bootstrap policy — emptied the security-tag owners in ${policy_file} instead"
                else
                    rm -f "${narrowed}" 2>/dev/null
                    policy_fail="${policy_file} gives an owner to security tag(s) and could not be narrowed, and there is no clean bootstrap policy"
                fi
            else
                policy_fail="${policy_file} could not be read to check its security-tag owners, and there is no clean bootstrap policy"
            fi
        fi
    else
        policy_fail="no headscale policy: none on the KEYS stick and no baked bootstrap policy"
    fi
    # POLICY GATE. /etc/headscale/policy.hujson is re-read once more, so headscale starts
    # only on a file that was just read and found clean. Anything else gets the deny-all
    # policy; when even that cannot be written, headscale is not started at all (and is
    # taken out of the runlevel) rather than run on an unchecked file or on none. That
    # this is the file headscale reads at startup is NOT assumed: the CONFIG GATE right
    # before the start below refuses any configuration that loads another one.
    local final_sec=""
    if [ -z "${policy_fail}" ]; then
        if [ ! -f /etc/headscale/policy.hujson ]; then
            policy_fail="/etc/headscale/policy.hujson is missing after staging"
        elif ! final_sec="$(headscale_policy_owned_security_tags /etc/headscale/policy.hujson)" \
             || [ -n "${final_sec}" ]; then
            policy_fail="/etc/headscale/policy.hujson is not clean on the final check"
        fi
    fi
    if [ -n "${policy_fail}" ]; then
        if headscale_stage_deny_all_policy; then
            headscale_policy_unprotected "deny-all" "${policy_fail}; the deny-all policy is in force (no node reaches another, no Tailscale SSH, no tag can be self-assigned) until a clean policy is loaded"
        else
            rm -f /etc/headscale/policy.hujson 2>/dev/null
            # Set aside like a CONFIG GATE refusal: a later restart must not start
            # headscale on whatever the configuration names instead.
            headscale_refuse_config "${policy_fail}; the deny-all policy could not be written either"
            return 1
        fi
    else
        rm -f /run/hugmesh/firewall-health/headscale_policy.unprotected 2>/dev/null || true
    fi
    policy_file=/etc/headscale/policy.hujson
    # ── Local-first endpoint: rewrite server_url BEFORE starting the server ──
    # The baked config.yaml ships server_url=http://127.0.0.1:8080 (a placeholder
    # that loopback-only peers cannot reach). provision_headscale_config resolves the
    # real endpoint (configured override else https://<this node's LAN IP>:8080),
    # makes headscale serve TLS for it when it should (provision_headscale_tls),
    # rewrites the single server_url line idempotently so LAN peers can register at
    # first boot, sets the MagicDNS base domain and renders the DERP block.
    [ -f /etc/headscale/config.yaml ] && provision_headscale_config /etc/headscale/config.yaml
    # Mesh control over Tor (OPT-IN): headscale runs without OIDC; first sign-in is the
    # pre-auth keys (no-op on lan). BEFORE the CONFIG GATE: this edit is line-based, so
    # the gate must judge the file it leaves, the one headscale starts on.
    mesh_control_oidc_off /etc/headscale/config.yaml

    # CONFIG GATE. Every check above is on /etc/headscale/policy.hujson, but headscale
    # loads the policy its EFFECTIVE configuration names (policy.mode, policy.path), and
    # that configuration came from the KEYS stick (headscale/config.yaml, or the
    # manifest's .headscale.config_file), next to any acl* / *.hujson files the stick
    # carries. A stick config that names another file, names none (headscale then runs
    # with no policy at all: allow-all), or selects database mode would put none of the
    # checks above in force. So headscale starts only when its own reading of its
    # configuration is policy.mode file with policy.path /etc/headscale/policy.hujson,
    # the one file the checks above, the deny-all fallback and the Layer-A renderer
    # (gen-headscale-policy.sh POLICY_OUT) all write. Anything else, including a
    # configuration that cannot be read, is REFUSED (headscale_refuse_config): headscale
    # is not started, is taken out of the runlevel, and the configuration is set aside so
    # that no later restart can start it on that configuration either. The deny-all
    # policy is no fallback here, because such a configuration does not read the file it
    # is staged in. This runs after this function's last edit to config.yaml (server_url,
    # base_domain, the Tor modes' OIDC removal) and right before the start; publish_cp_dns_record, which edits it
    # again later, runs the same check before its restart.
    local cfg_fail=""
    if ! cfg_fail="$(headscale_config_gate)"; then
        headscale_refuse_config "${cfg_fail} (the KEYS headscale/config.yaml must keep policy.mode: file and policy.path: /etc/headscale/policy.hujson)"
        return 1
    fi
    # A configuration passed the gate: an earlier refusal's marker (hugmesh-generator#1036) no longer applies.
    rm -f "${HEADSCALE_REFUSED_MARK:-/run/hugmesh/headscale.refused}" 2>/dev/null || true

    # LAN workers dial this node's headscale port before go-live
    # (resolve_control_endpoint). Hand that port to the node firewall.
    headscale_lan_control_marker /etc/headscale/config.yaml

    chown -R headscale:headscale /etc/headscale /var/lib/headscale /run/headscale
    chmod 0600 /var/lib/headscale/*.key 2>/dev/null || true

    rc-update add headscale default 2>/dev/null || true
    rc-service headscale start 2>/dev/null || warn "headscale failed to start"
    # Root-owned logfiles left by this inline start would EPERM headscale's unprivileged ordered restart — chown to the daemon user.
    chown headscale:headscale /var/log/headscale.log /var/log/headscale.err 2>/dev/null || true

    # Wait for the control server to come up, then create users + preauth keys
    local t=0
    while [ "${t}" -lt 15 ] && ! headscale users list >/dev/null 2>&1; do
        sleep 1; t=$((t + 1))
    done

    local nu j
    nu="$(jqm '.headscale.users // [] | length')"
    for ((j = 0; j < nu; j++)); do
        local u; u="$(jqm ".headscale.users[$j]")"
        headscale users create "${u}" 2>/dev/null \
            && log "Created headscale user ${u}" || true
    done

    local nk
    nk="$(jqm '.headscale.preauthkeys // [] | length')"
    mkdir -p /var/lib/headscale/preauthkeys
    for ((j = 0; j < nk; j++)); do
        local pu reuse ephem args key
        pu="$(jqm ".headscale.preauthkeys[$j].user")"
        reuse="$(jqm ".headscale.preauthkeys[$j].reusable // false")"
        ephem="$(jqm ".headscale.preauthkeys[$j].ephemeral // false")"
        args=(preauthkeys create --user "${pu}" --expiration 24h)
        [ "${reuse}" = "true" ] && args+=(--reusable)
        [ "${ephem}" = "true" ] && args+=(--ephemeral)
        key="$(headscale "${args[@]}" 2>/dev/null | tail -1)"
        if [ -n "${key}" ]; then
            echo "${key}" > "/var/lib/headscale/preauthkeys/${pu}.key"
            chmod 0600 "/var/lib/headscale/preauthkeys/${pu}.key"
            log "Created headscale preauth key for ${pu}"
        fi
    done

    # ── Fleet full-mesh ACL + subnet-route auto-approval + SSH ACL ────────
    # Load the fleet policy (tagOwners + autoApprovers + intra-fleet accepts +
    # the privileged-user-only Tailscale-SSH rule) so nodes can self-tag
    # (tag:hugmesh/+role), their advertised pod + service routes are
    # auto-approved, and ONLY the privileged user may open a Tailscale-SSH
    # session. Idempotent: re-running just re-applies.
    if [ -n "${policy_file}" ] && [ -f "${policy_file}" ]; then
        # Scope the SSH ACL to the provisioned privileged user (superadmin for
        # primary images / the building admin for mesh-extension images). The
        # @@TS_SSH_USER@@ placeholder is rewritten in place; root + others stay
        # denied an SSH session. Skipped cleanly if the file carries no SSH rule.
        if grep -q '@@TS_SSH_USER@@' "${policy_file}" 2>/dev/null; then
            local ssh_user; ssh_user="$(resolve_ssh_user)"
            # ssh_user is interpolated into a '/'-delimited sed rewriting the SSH ACL
            # (hujson). Validate fail-closed as a POSIX username (rejects '/ & \' and
            # newlines) then escape; on a malformed value leave the placeholder in place
            # so headscale grants SSH to nobody (fail-safe) rather than inject the ACL.
            if [[ "${ssh_user}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
                local ssh_user_esc; ssh_user_esc="$(printf '%s' "${ssh_user}" | sed -e 's/[&/\\]/\\&/g')"
                sed -i "s/@@TS_SSH_USER@@/${ssh_user_esc}/g" "${policy_file}"
                log "headscale SSH ACL scoped to privileged user '${ssh_user}' (root + others denied)"
            else
                warn "SSH ACL user '${ssh_user}' is not a valid username ([a-z_][a-z0-9_-]*) — leaving placeholder (no SSH granted)"
            fi
        fi
        # stderr was previously sent to /dev/null, which is exactly why this failure has
        # never been diagnosable: the warning guessed at two possible causes and printed
        # neither the real one. Capture it and say what actually went wrong.
        local policy_err policy_rc=0
        policy_err="$(headscale policy set -f "${policy_file}" 2>&1)" || policy_rc=$?
        if [ "${policy_rc}" -eq 0 ]; then
            log "Loaded headscale ACL policy from ${policy_file}"
        else
            warn "headscale policy set failed for ${policy_file}: ${policy_err:-<no output>}"
            # config.yaml ships policy.mode=file (specs/etc/headscale/config.yaml:42-44),
            # where the policy is read at STARTUP and `policy set` is not the reload path.
            # The @@TS_SSH_USER@@ substitution above runs AFTER `rc-service headscale
            # start` (earlier in this function), so with no reload the RUNNING server keeps
            # serving the PRE-substitution policy — i.e. the "SSH ACL scoped to privileged
            # user" line logged just above is not true of the live tailnet. (It fails
            # CLOSED: the unsubstituted literal placeholder matches no user, so nobody is
            # granted tailnet SSH. Misleading rather than dangerous — but the intended ACL
            # is not in force.) Restart so the rewritten file is actually loaded.
            #
            # NB this restart is the one that used to die on a root-owned
            # /var/log/headscale.log; see the checkpath in specs/etc/init.d/headscale.
            if rc-service headscale restart >/dev/null 2>&1; then
                log "headscale restarted to load ${policy_file} (policy.mode=file reloads at startup)"
            else
                warn "headscale restart FAILED — the running server is still using the policy it read at startup"
            fi
        fi
    else
        # The final gate above always leaves a checked policy file; one that is gone
        # by now was removed underneath this run. Never leave headscale serving without it.
        headscale_policy_unprotected "not-started" "${policy_file} disappeared after the final check; headscale is stopped"
        rc-service headscale stop 2>/dev/null || true
        return 1
    fi

    # Defensive backfill: approve the pod + service routes for any fleet node
    # that registered before the policy was loaded. autoApprovers makes this a
    # no-op for nodes that join afterwards. Routes/CIDRs mirror
    # kubernetes/kubeadm-config.yaml (podSubnet/serviceSubnet).
    # The approval itself lives in gen-headscale-policy.sh (approve_mesh_routes:
    # headscale 0.23 has `routes list`/`routes enable -r ID`, not the 0.25
    # `nodes approve-routes` this used to call, which silently did nothing on the
    # shipped version), and the same function runs on the 60s policy-sync cron,
    # so a node that advertised while headscale was mid-restart converges too.
    approve_mesh_routes_now
}

# headscale_deny_all_policy: prints the policy provision_headscale stages when it has
# no policy it can check and trust (a KEYS override it can neither read nor narrow,
# or no policy at all, with no clean baked bootstrap to use instead). Static text: no
# value from the KEYS stick or the rejected file ends up in it.
#   * acls and ssh are empty: no node reaches any other, nobody gets Tailscale SSH.
#   * No tag has an owner: tag:superadmin is listed with [] and every other tag
#     (tag:mesh_*, tag:dev_*, tag:dom_*, even tag:hugmesh) is unlisted, so headscale
#     refuses any tag a node advertises for itself. Forced tags still apply.
#   * The empty group is there only because headscale 0.23 refuses a policy with no
#     groups, hosts, acls and ssh entries at all ("empty policy") and does not start.
# Measured on headscale 0.23.0 + tailscale 1.78.1: headscale starts on it, both nodes'
# advertised tag:hugmesh and tag:superadmin land in invalid_tags, and every node's
# packet filter is empty.
headscale_deny_all_policy() {
    # Indented on purpose: no line of the text starts with "}", so the usual
    # awk '/^fn\(\)/,/^}/' extraction of this function still ends at its own brace.
    cat <<'HUJSON'
    {
      // keys-provision FAIL-CLOSED fallback: DENY-ALL. provision_headscale staged this
      // because it had no policy it could check and trust; the reason is in
      // /var/log/keys-provision.log. It grants nothing: no ACL, no SSH rule, and no tag
      // has an owner, so no node can claim a tag for itself. The control node's first
      // verified Layer-A sync (gen-headscale-policy.sh) replaces it, and so does
      // re-provisioning with a clean KEYS headscale/policy.hujson.
      "groups": {
        "group:keys-provision-deny-all": []
      },
      "tagOwners": {
        "tag:superadmin": []
      },
      "acls": [],
      "ssh": []
    }
HUJSON
}

# headscale_stage_deny_all_policy: write headscale_deny_all_policy over
# /etc/headscale/policy.hujson (temp file + rename, so a half-written file is never in
# place) after checking what was written. Returns 1 when it could not be staged; the
# caller must then not start headscale.
headscale_stage_deny_all_policy() {
    local tmp="/etc/headscale/policy.hujson.deny-all.$$" sec=""
    rm -f "${tmp}" 2>/dev/null
    if headscale_deny_all_policy > "${tmp}" 2>/dev/null \
       && sec="$(headscale_policy_owned_security_tags "${tmp}")" && [ -z "${sec}" ] \
       && mv -f "${tmp}" /etc/headscale/policy.hujson; then
        return 0
    fi
    rm -f "${tmp}" 2>/dev/null
    return 1
}

# headscale_policy_unprotected <state> <reason>: say that the headscale policy step
# failed closed, the way the host firewall reconcilers do (hugmesh-firewall-reconcile):
# an ERROR line, a daemon.crit syslog line, and the machine-readable first-boot health
# mark /run/hugmesh/firewall-health/headscale_policy.unprotected, which the QEMU
# assertions already fail on (tests/qemu/assertions.sh: no *.unprotected mark). <state>
# is deny-all (headscale runs the deny-all policy) or not-started. /run is tmpfs, so the
# mark is boot-scoped; keys-provision.log keeps the record. A run that loads a clean
# policy removes the mark.
headscale_policy_unprotected() {
    local mark=/run/hugmesh/firewall-health/headscale_policy.unprotected
    mkdir -p /run/hugmesh/firewall-health 2>/dev/null || true
    printf 'policy=/etc/headscale/policy.hujson\nstate=%s\nsince=%s\nreason=%s\n' \
        "$1" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$(printf '%s' "$2" | tr '\n' ' ')" > "${mark}" 2>/dev/null || true
    log "ERROR: headscale policy step FAILED CLOSED (${1}): ${2} — first-boot health marked UNPROTECTED (${mark})"
    have logger && logger -p daemon.crit -t keys-provision -- "headscale policy failed closed (${1}): ${2}" 2>/dev/null || true
}

# headscale_config_gate: exit 0 when headscale's own reading of its configuration is
# policy.mode file with policy.path /etc/headscale/policy.hujson (the checked file);
# otherwise prints why and exits 1. See the CONFIG GATE in provision_headscale.
headscale_config_gate() {
    local eff=""
    if ! eff="$(headscale_effective_policy_path)"; then
        echo "headscale's configuration does not load the checked policy file: ${eff}"
        return 1
    fi
    if [ "${eff}" != /etc/headscale/policy.hujson ]; then
        echo "headscale's configuration loads its policy from ${eff}, not from the checked /etc/headscale/policy.hujson"
        return 1
    fi
    return 0
}

# headscale_refuse_config <reason>: headscale is NOT to run (the CONFIG GATE refused its
# configuration, or the policy step could not even stage the deny-all). It is stopped and
# taken out of the runlevel, and every file headscale's config search would find in
# /etc/headscale (config.<ext>, in viper's extension list) is moved aside to
# <file>.refused. Stopping is not enough on its own: OpenRC's `restart` STARTS a
# stopped service, and later steps restart headscale (publish_cp_dns_record, the
# Layer-A policy-sync apply leg every minute, an operator), which would bring it up on
# the refused configuration. With no configuration headscale cannot start at all.
# Re-provisioning with a KEYS headscale/config.yaml that keeps policy.mode: file and
# policy.path: /etc/headscale/policy.hujson installs a configuration again.
#
# THE MARKER (hugmesh-generator#1036). The refusal first leaves HEADSCALE_REFUSED_MARK, THEN stops
# the service. The Layer-A policy-sync apply leg restarts headscale every minute and OpenRC's
# `restart` starts a stopped service, so a cron restart landing between the stop and the move
# below would start headscale on the configuration just refused. The init script's start_pre and
# gen-headscale-policy.sh's restart_headscale both refuse while the marker exists, so no restart
# path can win that race. provision_headscale removes it once a configuration passes the gate.
HEADSCALE_REFUSED_MARK="${HEADSCALE_REFUSED_MARK:-/run/hugmesh/headscale.refused}"
headscale_refuse_config() {
    local f left=""
    mkdir -p "$(dirname "${HEADSCALE_REFUSED_MARK:-/run/hugmesh/headscale.refused}")" 2>/dev/null || true
    printf 'since=%s\nreason=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$(printf '%s' "$1" | tr '\n' ' ')" \
        > "${HEADSCALE_REFUSED_MARK:-/run/hugmesh/headscale.refused}" 2>/dev/null \
        || warn "could not write ${HEADSCALE_REFUSED_MARK:-/run/hugmesh/headscale.refused}: a restart landing before the configuration is set aside could start headscale on it"
    rc-service headscale stop 2>/dev/null || true
    rc-update del headscale default 2>/dev/null || true
    for f in json toml yaml yml properties props prop hcl tfvars dotenv env ini; do
        f="/etc/headscale/config.${f}"
        [ -e "${f}" ] || [ -L "${f}" ] || continue
        mv -f "${f}" "${f}.refused" 2>/dev/null || rm -f "${f}" 2>/dev/null
        if [ -e "${f}" ] || [ -L "${f}" ]; then left="${left} ${f}"; fi
    done
    if [ -n "${left}" ]; then
        headscale_policy_unprotected "not-started" "$1; headscale is stopped, but its configuration could not be set aside (${left# }), so a later restart could start it on it"
    else
        headscale_policy_unprotected "not-started" "$1; headscale is NOT started and its configuration is set aside as /etc/headscale/config.*.refused"
    fi
}

# headscale_effective_policy_path: prints the policy FILE headscale will load at its
# next start, as headscale itself resolves its configuration. Exit 0 = file mode and a
# plain absolute policy.path (printed). Exit 1 = anything else, with the reason printed
# instead: database mode, no policy.path (headscale then starts with no policy at all,
# i.e. allow-all), a relative or odd path, or a configuration headscale cannot read.
# WHY headscale's own reading and not a read of config.yaml: headscale (viper over
# yaml.v3) matches keys in any case (Policy:, PATH:), lets a top-level dotted key
# (policy.path:) win over the nested one, merges <<: anchors, resolves a relative path
# against the config directory, treats CR, NEL, U+2028 and U+2029 as line breaks, lets a
# multi-line quoted scalar swallow a later "policy:" block, reads only the first YAML
# document, and prefers /etc/headscale/config.json or config.toml over config.yaml.
# Measured on the pinned headscale 0.23.0: each of these made it load a different file
# from the one a line-by-line read of config.yaml finds. `headscale dumpConfig` (hidden;
# present in 0.23.0 and 0.26.1) runs the same config search and resolution as
# `headscale serve` and writes the result, normalised, to /etc/headscale/config.dump.yaml.
#   * Its exit status says nothing (it prints "Failed to dump config" and exits 0), so
#     the dump is removed first and must exist, non-empty, afterwards.
#   * -o json switches off headscale's update check (no network).
#   * It runs from / with every HEADSCALE_* variable unset, as the openrc service does.
#     The daemon's own environment is not visible from here; the image's init script
#     sets no HEADSCALE_* variable and nothing on the KEYS stick can. That is the
#     boundary of this check.
#   * The dump repeats the whole configuration (inline secrets too), so it is deleted
#     again before this returns.
#   * Its policy block is read strictly: exactly one top-level "policy:", nothing in it
#     but one mode and one path line; any other shape is refused.
headscale_effective_policy_path() {
    local dump=/etc/headscale/config.dump.yaml res="" rc=0
    rm -f "${dump}" 2>/dev/null
    if [ -e "${dump}" ] || [ -L "${dump}" ]; then
        echo "a stale ${dump} could not be removed, so headscale's reading of its configuration cannot be told apart from it"
        return 1
    fi
    (
        cd / || exit 1
        for v in $(compgen -A export -X '!HEADSCALE_*'); do unset "${v}"; done
        umask 077
        timeout 60 headscale dumpConfig -o json
    ) >/dev/null 2>&1
    if [ -L "${dump}" ] || [ ! -f "${dump}" ] || [ ! -s "${dump}" ]; then
        rm -f "${dump}" 2>/dev/null
        echo "headscale dumpConfig wrote no configuration dump, so headscale could not read its configuration"
        return 1
    fi
    # (Every line of the awk program keeps its braces balanced and has no double quote
    # before its last `}`, and the last `}` is followed by a space, not the closing
    # quote: the shell-group model in
    # tests/scripts/test-eso-provider-refs.sh reads this file line by line and counts
    # a `{` / `}` between blanks as grouping. The END rules run in order, and the first
    # `exit 1` ends the program.)
    res="$(awk '
        function clean(s) { gsub(/[^A-Za-z0-9_.\/:@ -]/, "?", s); return substr(s, 1, 120) }
        /^policy:$/          { blocks++; inb = 1; next }
        /^[^ ]/              { inb = 0; if (tolower($0) ~ /^[^a-z0-9_ ]?policy/) odd++; next }
        inb && /^    mode: / { nm++; mode = substr($0, 11); next }
        inb && /^    path: / { np++; path = substr($0, 11); next }
        inb                  { odd++ }
        END { if (blocks != 1 || odd || nm != 1 || np > 1) { print "the dump has no single plain policy block (mode and path only)"; exit 1 } }
        END { if (mode == "database") { print "policy.mode is database: headscale loads whatever policy its database holds, which keys-provision cannot check before headscale starts"; exit 1 } }
        END { if (mode != "file") { print "policy.mode is \"" clean(mode) "\", not file"; exit 1 } }
        END { if (np == 0) { print "it names no policy.path: headscale would start with no policy at all (allow-all)"; exit 1 } }
        END { if (path !~ /^\/[A-Za-z0-9_.\/-]+$/) { print "policy.path \"" clean(path) "\" is not a plain absolute path"; exit 1 } }
        END { print path } ' "${dump}" 2>/dev/null)" || rc=1
    rm -f "${dump}" 2>/dev/null
    [ -n "${res}" ] || { echo "the configuration dump could not be read"; return 1; }
    printf '%s\n' "${res}"
    return "${rc}"
}

# Run the renderer's mesh-route approval once, now (see provision_headscale).
approve_mesh_routes_now() {
    local mesh_routes
    mesh_routes="$(jqm '.tailscale.mesh_routes // "10.244.0.0/16,10.96.0.0/12"')"
    [ -n "${mesh_routes}" ] && [ "${mesh_routes}" != "null" ] || mesh_routes="10.244.0.0/16,10.96.0.0/12"
    if [ -x /usr/sbin/gen-headscale-policy.sh ]; then
        HUGMESH_MESH_ROUTES="${mesh_routes}" /usr/sbin/gen-headscale-policy.sh --approve-routes 2>/dev/null || true
    fi
}

# ── Stable MagicDNS control-plane record (autodiscovery anchor) ────
# Give the k8s control plane a fixed, role-independent name resolvable over the
# tailnet so additional control-plane nodes + workers + freshly-joined mesh
# nodes can target it WITHOUT a baked-in CP IP. We map .mesh.cp_dns_name
# (default kube-api.<base_domain>) -> the control node's TAILNET IP via
# headscale dns.extra_records, then reload headscale so MagicDNS serves it.
# Idempotent: re-running replaces the managed block. Only meaningful on the
# control (headscale) node, after it has joined its own tailnet.
publish_cp_dns_record() {
    have headscale || return 0
    [ -f /etc/headscale/config.yaml ] || return 0
    local cpname tip
    cpname="$(resolve_cp_dns_name)"
    [ -n "${cpname}" ] || return 0
    # This node's tailnet IP (it is the control plane / first CP). Prefer the
    # local client; fall back to whatever headscale recorded for this node.
    tip="$(tailscale ip -4 2>/dev/null | head -1)"
    if [ -z "${tip}" ] && have headscale; then
        tip="$(headscale nodes list -o json 2>/dev/null \
                | jq -r --arg h "$(hostname)" '.[] | select(.given_name==$h or .name==$h) | .ip_addresses[]?' 2>/dev/null \
                | grep -E '^100\.' | head -1)"
    fi
    [ -n "${tip}" ] || { warn "No tailnet IP yet for CP DNS record ${cpname} — skipping"; return 0; }
    # The restart below also picks up a serving certificate that names this node's
    # tailnet address, which only exists now (provision_headscale_tls).
    headscale_tls_cover_address "${tip}" \
        || warn "headscale TLS: could not add the tailnet address ${tip} to the serving certificate"

    # Build a managed extra_records block and splice it into config.yaml,
    # replacing any previous managed block. headscale 0.23.x accepts an inline
    # dns.extra_records list of {name,type,value}.
    # The edit goes to a temp file beside config.yaml and is renamed over it (hugmesh-generator#1036): a
    # write that fails part-way (I/O error, full disk) leaves the OLD config.yaml whole instead of a
    # truncated one. The temp name is not one headscale's config search reads (config.<ext> only).
    # Whether or not the write landed, the config gate below still runs before anything restarts.
    local wrote=0
    if python3 - "$cpname" "$tip" <<'PY' 2>/dev/null
import sys, re, os, shutil
cpname, tip = sys.argv[1], sys.argv[2]
p = "/etc/headscale/config.yaml"
p = os.path.realpath(p)
txt = open(p).read()
block = ("  # >>> hugmesh cp dns (managed)\n"
         "  extra_records:\n"
         f"    - name: \"{cpname}\"\n"
         "      type: \"A\"\n"
         f"      value: \"{tip}\"\n"
         "  # <<< hugmesh cp dns (managed)\n")
# Drop any prior managed block.
txt = re.sub(r"  # >>> hugmesh cp dns \(managed\).*?  # <<< hugmesh cp dns \(managed\)\n",
             "", txt, flags=re.S)
# Insert under the top-level dns: mapping (after its first line).
lines = txt.splitlines(keepends=True)
out, inserted = [], False
for i, ln in enumerate(lines):
    out.append(ln)
    if not inserted and re.match(r"^dns:\s*$", ln):
        out.append(block); inserted = True
if not inserted:
    out.append("\ndns:\n  magic_dns: true\n"); out.append(block)
tmp = p + ".hugmesh-new"
try:
    with open(tmp, "w") as fh:
        fh.write("".join(out))
        fh.flush()
        os.fsync(fh.fileno())
    shutil.copymode(p, tmp)
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
    then
        wrote=1
    else
        warn "Failed to write CP DNS record: /etc/headscale/config.yaml was left as it was"
    fi
    chown headscale:headscale /etc/headscale/config.yaml 2>/dev/null || true
    [ "${wrote}" = 1 ] && log "Published MagicDNS CP record ${cpname} -> ${tip}"
    # This edit comes AFTER provision_headscale's CONFIG GATE, and the restart below
    # makes headscale read it, so the gate runs again first. The managed-block removal
    # above deletes everything between its two marker lines: a KEYS config.yaml that put
    # its policy: block between them passed the first gate and, measured on headscale
    # 0.23.0, came back from this rewrite with no policy.path (allow-all).
    local cfg_fail=""
    if ! cfg_fail="$(headscale_config_gate)"; then
        headscale_refuse_config "after the CP DNS record was written: ${cfg_fail}"
        return 0
    fi
    # Nothing was written, so there is nothing for headscale to re-read: the gate above kept the old
    # file honest, and a restart (which would drop this node's session for no change) is skipped.
    [ "${wrote}" = 1 ] || return 0
    # headscale 0.23 reads dns.extra_records at startup only (SIGHUP reloads the
    # policy, not the config), so this is a restart, not a reload — and it happens
    # under this node's own tailscaled session. control_client_regain (called by
    # provision_tailscale right after this) checks that session survived.
    rc-service headscale restart 2>/dev/null || warn "headscale reload after CP DNS record failed"
}

# ── The control node's own mesh client ─────────────────────────────
# Where the CONTROL node's own tailscaled logs in: headscale on loopback, at the
# port config.yaml's listen_addr names (8080 unless the image changed it), over
# https when headscale serves TLS itself (provision_headscale_tls: the default since
# 2026-11-10; its certificate names 127.0.0.1, and this node trusts the mesh CA
# through provision_certs), else over http.
#
# Why loopback and not resolve_endpoint (the LAN / mesh address the FLEET dials).
# Observed 2026-11-04 (rpi5 pki, tailscale 1.78.1 against headscale 0.23.0 on
# http://10.77.0.13:8080): publish_cp_dns_record restarts headscale a few seconds
# after this node's `tailscale up`; the client's next control dial logs
# "controlhttp: forcing port 443 dial due to recent noise dial", then 35x
# "PollNetMap: Post https://10.77.0.13:8080/machine/map: ... context deadline
# exceeded" over six minutes, Online=false, and headscale lists the node offline.
# tailscale's control/controlhttp/client.go (v1.78.1): Dialer.forceNoise443() is
# true whenever the previous noise dial was "recent" (HealthTracker, < 2 min, and
# every retry re-stamps it), and dialHost() then never starts the plaintext
# attempt ("if !forceTLS || u443 == nil { go try(u80) }") and, with only the 443
# attempt failed, waits for the context deadline. headscale serves no :443, so
# the client never reconnects until tailscaled is restarted.
# control/controlclient/noise.go (same tag) derives the ports from the login
# server URL: an explicit http://IP:PORT gets httpsPort=443 — unless the host is
# "127.0.0.1" or "localhost", where httpsPort is left empty (NoPort), u443 is nil
# and the plaintext dial is always started. So the control node's own client,
# logged in over loopback, cannot be stranded by a headscale restart — and the
# restarts the product makes (publish_cp_dns_record above, the policy load in
# provision_headscale, gen-headscale-policy.sh on every rendered change) stop
# costing the control node its session. The FLEET still dials the address
# resolve_endpoint gives; that is a worker-side exposure to the same lockout
# and is documented, not changed, here.
# With https://127.0.0.1:<port> (headscale serving TLS) the same file derives
# httpsPort=<port> and httpPort=80: the forced TLS dial goes to headscale's own
# listener, so a forced "443" dial now reaches it too. An https server_url is also
# what moves the FLEET out of that lockout: its clients' TLS dial is headscale's port.
HEADSCALE_CONFIG="${HEADSCALE_CONFIG:-/etc/headscale/config.yaml}"
control_self_login_server() {
    local port="" la tls scheme=http
    la="$(sed -n 's/^listen_addr:[[:space:]]*//p' "${HEADSCALE_CONFIG}" 2>/dev/null | head -1 | tr -d "\"' ")"
    port="${la##*:}"
    [[ "${port}" =~ ^[0-9]{1,5}$ ]] || port=8080
    # The certificate keys-provision issues (provision_headscale_tls) names 127.0.0.1;
    # an operator's own tls_cert_path may not, so that case keeps the server_url.
    tls="$(sed -n 's/^tls_cert_path:[[:space:]]*//p' "${HEADSCALE_CONFIG}" 2>/dev/null | head -1 | sed -e 's/[[:space:]]#.*$//' | tr -d "\"' ")"
    if [ -n "${tls}" ] && [ "${tls}" != "${HEADSCALE_TLS_CERT:-/var/lib/headscale/tls.crt}" ]; then
        la="$(sed -n 's/^server_url:[[:space:]]*//p' "${HEADSCALE_CONFIG}" 2>/dev/null | head -1 | tr -d "\"' ")"
        [ -n "${la}" ] && { printf '%s' "${la}"; return 0; }
    fi
    [ -n "${tls}" ] && scheme=https
    printf '%s://127.0.0.1:%s' "${scheme}" "${port}"
}

# After the headscale restart publish_cp_dns_record makes: wait for headscale to
# answer again, then make sure this node's own client is back on it. A client that
# does not report Online within the window is restarted (a fresh tailscaled has
# no "recent noise dial" and dials the plaintext port again — see above) and
# re-checked. Bounded at every step; keys-provision runs before sshd.
control_client_regain() {
    have tailscale || return 0
    local i online="" hs_ok=false
    for ((i = 0; i < 30; i++)); do
        headscale nodes list >/dev/null 2>&1 && { hs_ok=true; break; }
        sleep 2
    done
    ${hs_ok} || warn "headscale did not answer within 60s of its restart — checking the mesh client anyway"
    for ((i = 0; i < 20; i++)); do
        online="$(tailscale status --json 2>/dev/null | jq -r '.Self.Online // false' 2>/dev/null)"
        [ "${online}" = true ] && break
        sleep 3
    done
    if [ "${online}" = true ]; then
        log "control node's mesh client is Online after the headscale restart"
        return 0
    fi
    warn "control node's mesh client is NOT online 60s after the headscale restart — restarting tailscaled (tailscale 1.78 keeps forcing a port-443 control dial after a recent failure until the daemon restarts)"
    rc-service tailscaled restart >/dev/null 2>&1 || { warn "tailscaled restart failed"; return 0; }
    online=""
    for ((i = 0; i < 20; i++)); do
        online="$(tailscale status --json 2>/dev/null | jq -r '.Self.Online // false' 2>/dev/null)"
        [ "${online}" = true ] && break
        sleep 3
    done
    if [ "${online}" = true ]; then
        log "control node's mesh client is Online after the tailscaled restart"
    else
        warn "control node's mesh client is still not online after the tailscaled restart (see 'tailscale status'; the fleet's workers cannot see a peer that is offline on the control server)"
    fi
    return 0
}

# ── Tailscale client ───────────────────────────────────────────────
# control_url_tls_migrate <login-url> — check the control server this node is about
# to log in to, and set CONTROL_URL to the URL to use. Since 2026-11-10 the pki
# node's headscale serves HTTPS on its own port by default (provision_headscale_tls),
# so a stick written for the old default, http://<pki>:<port>, would dial plain HTTP
# at a TLS listener. With curl available and the server answering:
#   http://<host>:<port> whose server now speaks TLS -> https://<host>:<port>
#     (migrated; when the certificate does not verify against this node's trust store,
#     that is said loudly: the mesh CA is missing from this stick);
#   http:// that still answers plain HTTP -> kept, with the relay limit stated;
#   https:// whose certificate this node does not trust -> kept, said loudly.
# A server that does not answer yet is left as written. Any HTTP status counts as an
# answer (a front may protect /health); only the TLS layer is being asked.
control_url_tls_migrate() {
    CONTROL_URL="$1"
    command -v curl >/dev/null 2>&1 || return 0
    local parts scheme host port hp to="${CONTROL_PROBE_TIMEOUT:-5}"
    parts="$(headscale_url_parts "$1")" || return 0
    read -r scheme host port <<<"${parts}"
    hp="${host}"; [[ "${host}" == *:* ]] && hp="[${host}]"
    [ -n "${port}" ] && hp="${hp}:${port}"
    _ctl_answers() { [ "$(curl -sS "$@" -m "${to}" -o /dev/null -w '%{http_code}' 2>/dev/null)" != "000" ]; }
    if [ "${scheme}" = http ]; then
        [ -n "${port}" ] && [ "${port}" != 80 ] || return 0
        if _ctl_answers "https://${hp}/health"; then
            CONTROL_URL="https://${hp}"
            log "control server ${1} now serves HTTPS (its certificate verifies against this node's trust store) — logging in at ${CONTROL_URL}"
        elif _ctl_answers -k "https://${hp}/health"; then
            CONTROL_URL="https://${hp}"
            warn "control server ${1} now serves HTTPS with a certificate this node does NOT trust — logging in at ${CONTROL_URL} will FAIL until the mesh CA is on this KEYS stick (certs/cluster-ca.crt from the pki stick; provision_certs installs it)"
        elif _ctl_answers "http://${hp}/health"; then
            warn "control server ${1} serves plain HTTP — this node joins, but the embedded DERP relay cannot carry its traffic (docs/HEADSCALE-DERP.md)"
        else
            log "control server ${1} does not answer yet — logging in at it as written"
        fi
    elif ! _ctl_answers "https://${hp}/health"; then
        if _ctl_answers -k "https://${hp}/health"; then
            warn "control server ${1} presents a certificate this node does NOT trust — the join will FAIL until the mesh CA is on this KEYS stick (certs/cluster-ca.crt from the pki stick; provision_certs installs it)"
        elif _ctl_answers "http://${hp}/health"; then
            # Not downgraded: an https:// login server is what the stick asked for.
            warn "control server ${1} answers only PLAIN HTTP (its headscale got no TLS certificate: no mesh CA key on the pki stick) — this node will NOT join at https://; fix the pki node, or set this stick's login_server to http://${hp} (no relay then)"
        else
            log "control server ${1} does not answer yet — its certificate could not be checked"
        fi
    fi
    unset -f _ctl_answers
    return 0
}

provision_tailscale() {
    have tailscaled || { log "tailscaled not installed — skipping"; return 0; }
    local enabled
    enabled="$(jqm '.tailscale.enabled // false')"
    if [ "${enabled}" != "true" ]; then
        log "tailscale disabled in manifest — removing from runlevel"
        rc-update del tailscaled default 2>/dev/null || true
        rc-service tailscaled stop 2>/dev/null || true
        return 0
    fi

    # Mesh control over Tor, Tor only, and the Tor path cannot run here: FAIL CLOSED,
    # before tailscaled even starts. With no login server `tailscale up` would dial
    # Tailscale's own control plane over the clearnet (and hand it the pre-auth key);
    # with the LAN / baked / .nodes[] one it would leave Tor. An explicit
    # .tailscale.login_server, .headscale.server_url or .mesh.endpoint is the
    # operator's and still wins (resolve_control_endpoint returns those first).
    if [ "$(jqm '.headscale.enabled // false')" != "true" ] && mesh_control_blocked; then
        local explicit_login; explicit_login="$(jqm '.tailscale.login_server // ""')"
        if { [ -z "${explicit_login}" ] || [ "${explicit_login}" = "null" ]; } \
           && [ -z "$(resolve_control_endpoint 2>/dev/null)" ]; then
            warn "tailscale: mesh control transport onion (Tor only), but the Tor path cannot run on this node — tailscaled is STOPPED and taken out of the runlevel; no other control path is dialled. Build the image with --mesh-control-transport onion (tor + socat) and make the sticks with a valid control name and onion, then re-run keys-provision."
            rc-service tailscaled stop 2>/dev/null || true
            rc-update del tailscaled default 2>/dev/null || true
            return 0
        fi
    fi

    mkdir -p /var/lib/tailscale /run/tailscale
    rc-update add tailscaled default 2>/dev/null || true
    rc-service tailscaled start 2>/dev/null || warn "tailscaled failed to start"
    sleep 2

    local akf authkey login up_args
    akf="$(jqm '.tailscale.authkey_file // "tailscale/authkey"')"
    [ -f "${BASE}/${akf}" ] && authkey="$(tr -d '[:space:]' < "${BASE}/${akf}")" || authkey=""
    # Control-node self-join: on the headscale node the KEYS stick carries no
    # tailscale/authkey (it MINTS keys). Fall back to the preauth key headscale
    # just minted for the fleet user so the control node also joins its own mesh
    # (advertises tag:hugmesh + pod/service routes, --accept-routes). Without
    # this the pki node stays off the tailnet and its pki-tier pods/ClusterIPs
    # (Vault, Casdoor, headscale, control-plane) are unreachable cross-node.
    if [ -z "${authkey}" ]; then
        local mintkey
        mintkey="$(ls -1 /var/lib/headscale/preauthkeys/*.key 2>/dev/null | head -1)"
        [ -n "${mintkey}" ] && [ -f "${mintkey}" ] && {
            authkey="$(tr -d '[:space:]' < "${mintkey}")"
            [ -n "${authkey}" ] && log "Using locally-minted headscale preauth key for control-node self-join"
        }
    fi
    login="$(jqm '.tailscale.login_server // ""')"
    # Local-first: if no explicit login_server, derive the control server URL.
    # On the CONTROL node (headscale enabled) its OWN client logs in over
    # loopback (control_self_login_server: the headscale listen port on
    # 127.0.0.1); the endpoint peers dial (resolve_endpoint: override / LAN IP)
    # still goes into headscale's server_url and the fleet's sticks. On a WORKER
    # / additional CP it is resolve_control_endpoint -> the PKI node (override /
    # before go-live the confirmed pki LAN address .mesh.pki_lan_ip / brand
    # HEADSCALE_URL / the pki row of .nodes[]), never the worker's own LAN IP. So a
    # pre-public-domain worker reaches the control server over the LAN even when
    # its image was baked with a public HEADSCALE_URL that cannot answer yet.
    if [ -z "${login}" ] || [ "${login}" = "null" ]; then
        if [ "$(jqm '.headscale.enabled // false')" = "true" ]; then
            login="$(control_self_login_server)"
        else
            login="$(resolve_control_endpoint)"
        fi
        [ -n "${login}" ] && log "tailscale login_server defaulted to ${login}"
    fi
    # Any login server but the control node's own loopback one: check it speaks the
    # scheme the URL says (the old http:// default moved to https).
    case "${login}" in
        ""|null|http://127.0.0.1:*|https://127.0.0.1:*) ;;
        *) control_url_tls_migrate "${login}"; login="${CONTROL_URL:-${login}}" ;;
    esac
    up_args="$(jqm '.tailscale.up_args // ""')"
    if [ -n "${authkey}" ]; then
        local cmd=(tailscale up --authkey "${authkey}")
        # BOUNDED. keys-provision runs before sshd, and `tailscale up` with no
        # --timeout blocks until the node is Running — so a control server that is
        # unreachable at first boot (down, or a NIC not yet up) froze the whole boot
        # with no way in. tailscaled keeps the prefs and keeps trying after this
        # returns. .tailscale.up_timeout overrides; an explicit --timeout in up_args wins.
        local ts_to; ts_to="$(jqm '.tailscale.up_timeout // "120s"')"
        [[ "${ts_to}" =~ ^[0-9]+[smh]$ ]] || ts_to="120s"
        [[ " ${up_args} " == *" --timeout"* ]] || cmd+=(--timeout "${ts_to}")
        [ -n "${login}" ] && [ "${login}" != "null" ] && cmd+=(--login-server "${login}")
        # shellcheck disable=SC2206
        [ -n "${up_args}" ] && [ "${up_args}" != "null" ] && cmd+=(${up_args})
        # HARDENED DEFAULT: expose Tailscale SSH (--ssh) so the operator can reach
        # the node over the tailnet — but ONLY as the privileged user, enforced by
        # the headscale SSH ACL (provision_headscale, scoped to resolve_ssh_user;
        # root + others denied). Opt out per-node with .tailscale.ssh=false; or if
        # up_args already carries --ssh we don't duplicate it. SSH stays tailnet-
        # only (Tailscale SSH binds the tailnet, not the public interface).
        local ts_ssh; ts_ssh="$(jqm '.tailscale.ssh // true')"
        if [ "${ts_ssh}" != "false" ] && [[ " ${up_args} " != *" --ssh "* ]]; then
            cmd+=(--ssh)
        fi
        if "${cmd[@]}" 2>/dev/null; then
            log "tailscale up succeeded"
        else
            warn "tailscale up failed"
        fi
    fi

    # On the control (headscale) node, now that we are on the tailnet, publish
    # the stable MagicDNS control-plane record so additional CPs / workers /
    # autodiscovering nodes can resolve the API endpoint over the mesh. That
    # publish restarts headscale under this node's own client, so the client's
    # control session is checked (and the daemon restarted if it lost it) right
    # after — see control_client_regain.
    if [ "$(jqm '.headscale.enabled // false')" = "true" ] && have headscale; then
        publish_cp_dns_record
        control_client_regain
        approve_mesh_routes_now
        # Layer-A: wire the headscale-policy renderer + server-forced-tag pass +
        # boot/cron sync (CENTRALIZED on the control node ONLY). The socket + mesh
        # are up now, so the first best-effort render can apply immediately if the
        # BFF /export is already reachable; otherwise the baked bootstrap policy
        # holds (no mesh outage). gated internally on headscale.enabled.
        provision_headscale_policy_sync
    fi
}

# The optional ML-DSA-87 half of the registry key. Once on the node, every signed export must carry
# a valid signaturePq as well (registry-verify.sh verify_pq), so it is never removed here.
stage_registry_pq_pub() {
    local src="${BASE}/device-registry/registry-pub.mldsa87"
    [ -s "${src}" ] || return 0
    if cp -f "${src}" "$1/registry-pub.mldsa87" && chmod 0644 "$1/registry-pub.mldsa87"; then
        log "registry: installed the BAKED ML-DSA-87 public key (exports need both signatures)"
    else
        warn "registry: could not install registry-pub.mldsa87; exports are checked with Ed25519 only"
    fi
}

# ── Device-license registry (Layer-B per-node sshd enforcement) ────
# Wire the signed-export-driven sshd key source on the CORRECT node class. This is
# the load-bearing host boundary (Layer-A headscale is advisory until the OIDC
# join lands), shipped FIRST and INDEPENDENT of policy.hujson.
#
# HOST-KEY MODEL (Option (A), the only defensible choice — see
# hugmesh-device-license-registry memory):
#   * owner_type==ADMIN (mesh-extension nodes): the registry IS the key source.
#     We stage device-registry.conf (AuthorizedKeysFile none + AuthorizedKeysCommand
#     + AuthorizedKeysCommandUser nobody), install break-glass.conf, bake node.env
#     (MACHINE_KEY_FP + MESH_ID + the BFF transport config), copy the BAKED
#     registry public verifying key, prime the (empty => fail-closed) cache, and
#     enable the sync service + 60s cron. The enforcement drop-in is NOT placed in
#     sshd_config.d yet — the sync agent flips it on the FIRST verified sync
#     (Option (i) bootstrap gate, mirroring selinux-enforce-gate) so the #66-baked
#     admin key remains the bootstrap key until a real signed export exists (no
#     first-boot brick).
#   * owner_type==SUPERADMIN (primary / core nodes, the DEFAULT): DO NOTHING to
#     sshd. The #66 install_authorized_keys path stays the SOLE key source for the
#     superadmin owner; we never install the command/conf. A core node's export
#     entry does not exist by design (the BFF SKIPS superadmin-owned nodes), so an
#     AuthorizedKeysCommand here would lock the owner out — the structural reason
#     a core node is simply NOT a registry-enforced node. Reachability for the
#     superadmin is the Layer-A headscale concern.
#
# NO client (laptop/Chromebook) Layer-B: client images are decrypt-to-desktop
# end-user devices, not SSH-serving cluster nodes; they neither run the command
# nor the sync agent (image_type=client is an inventory record, not an sshd host).
provision_device_registry() {
    local reg_dir=/etc/hugmesh/registry
    local cache_dir=/var/lib/hugmesh/device-registry

    # (a) Resolve the OWNER TYPE / image class. Today only PRIMARY images exist
    # (the admin mesh-extension build path is the documented TODO), so the SAFE
    # default is SUPERADMIN; ADMIN is selected explicitly via the manifest. Honour
    # (in precedence) .device_registry.owner_type, else an ADMIN image_type, else
    # SUPERADMIN. .device_registry.image_type∈{primary,mesh-extension,client}.
    local owner_type image_type
    owner_type="$(device_registry_owner_type)"
    image_type="$(jqm '.device_registry.image_type // ""')"

    if [ "${owner_type}" != "ADMIN" ]; then
        # (c) SUPERADMIN / core / client: registry-enforced sshd is NOT installed.
        log "device-registry: owner_type=${owner_type} (image_type=${image_type:-primary}) — KEEPING #66 owner-key sshd; NOT installing registry enforcement (correct for core/client nodes)"
        return 0
    fi

    # ── owner_type==ADMIN: install Layer-B enforcement (gated, fail-closed) ─────
    log "device-registry: owner_type=ADMIN (mesh-extension) — installing Layer-B sshd enforcement (gated on first verified sync)"
    mkdir -p "${reg_dir}" "${cache_dir}"
    # The cache + baked pub + node.env must be readable by AuthorizedKeysCommandUser
    # =nobody. They carry NO private material (fingerprints + a public key only).
    chmod 0755 "${cache_dir}" "${reg_dir}" 2>/dev/null || true

    # The lookup + sync + verify helper are BAKED into the image rootfs by the
    # builders. Sanity-check they are present + executable (additive: a stale image
    # without them just stays in bootstrap, never bricks).
    [ -x /usr/sbin/hugmesh-authorized-keys-lookup ] \
        || warn "device-registry: /usr/sbin/hugmesh-authorized-keys-lookup missing from image (Layer-B will fail-closed deny until baked)"
    [ -x /usr/sbin/hugmesh-device-registry-sync ] \
        || warn "device-registry: /usr/sbin/hugmesh-device-registry-sync missing from image (no sync; cache stays empty)"
    [ -r /usr/lib/hugmesh/registry-verify.sh ] \
        || warn "device-registry: /usr/lib/hugmesh/registry-verify.sh missing from image (verify unavailable)"

    # Install the break-glass drop-in (console/loopback-only, default-OFF — the
    # referenced /etc/ssh/break-glass.keys is absent, so it yields NO bypass until
    # an operator physically drops a key). The staged copy lives at
    # ${reg_dir}/break-glass.conf (baked); place it into sshd_config.d now so the
    # console recovery path exists even before the enforcement gate flips.
    if [ -f "${reg_dir}/break-glass.conf" ]; then
        cp -f "${reg_dir}/break-glass.conf" /etc/ssh/sshd_config.d/break-glass.conf
        chmod 0644 /etc/ssh/sshd_config.d/break-glass.conf
        log "device-registry: installed console-only break-glass drop-in (default-OFF)"
    else
        warn "device-registry: break-glass.conf not baked at ${reg_dir} — console break-glass unavailable"
    fi
    # The enforcement drop-in (device-registry.conf) is STAGED at ${reg_dir} and
    # left OUT of sshd_config.d — the sync agent installs it on the FIRST verified
    # sync (Option (i) gate). It is baked to ${reg_dir}/device-registry.conf by the
    # builders. If absent, warn (the node stays bootstrap forever, never enforced).
    [ -f "${reg_dir}/device-registry.conf" ] \
        || warn "device-registry: device-registry.conf not staged at ${reg_dir} — enforcement gate can never flip (staying bootstrap)"

    # ── Baked node identity (NEVER self-claimed at SSH time) ───────────────────
    # MACHINE_KEY_FP: the node's headscale machine-key fingerprint. Preferred
    # source = KEYS/device-registry/machine_key_fp (baked by gen-provision-keys).
    # If empty (the fp is minted only at `tailscale up`), populate it POST-join
    # from local tailscale state and PIN it write-once. MESH_ID: KEYS file else
    # .mesh / .device_registry.mesh_id.
    local mkey mesh_id
    mkey=""
    [ -f "${BASE}/device-registry/machine_key_fp" ] && mkey="$(tr -d '[:space:]' < "${BASE}/device-registry/machine_key_fp" 2>/dev/null)"
    if [ -z "${mkey}" ]; then
        # POST-join self-read (write-once below). The headscale machine-key fp this
        # node reports locally MUST equal what the admin-bff stored in
        # device_registry.machine_key_fp — an fp-format mismatch fails closed
        # (everyone denied). This alignment is the highest-risk integration point;
        # see the PR body / device-registry README.
        mkey="$(tailscale status --json 2>/dev/null | jq -r '.Self.PublicKey // empty' 2>/dev/null)"
        [ -n "${mkey}" ] && log "device-registry: read MACHINE_KEY_FP from local tailscale state (post-join, write-once)"
    fi
    mesh_id="$(jqm '.device_registry.mesh_id // ""')"
    { [ -z "${mesh_id}" ] || [ "${mesh_id}" = "null" ]; } && mesh_id="$(jqm '.mesh.id // ""')"
    { [ -z "${mesh_id}" ] || [ "${mesh_id}" = "null" ]; } && [ -f "${BASE}/device-registry/mesh_id" ] \
        && mesh_id="$(tr -d '[:space:]' < "${BASE}/device-registry/mesh_id" 2>/dev/null)"

    # BFF /export transport config (the SUPERADMIN-equivalent in-cluster mTLS
    # identity). All optional: a missing URL/cert leaves the sync agent a verified
    # no-op (bootstrap/offline) and the node fail-closes to break-glass + the #66
    # baked key until a cert + reachable BFF land (EXPORT-TRANSPORT open issue).
    local bff_url bff_cert bff_key bff_ca
    bff_url="$(jqm '.device_registry.bff_export_url // ""')"
    bff_cert="$(jqm '.device_registry.bff_client_cert // ""')"
    bff_key="$(jqm '.device_registry.bff_client_key // ""')"
    bff_ca="$(jqm '.device_registry.bff_ca // "/etc/hugmesh/pki/ca-chain.crt"')"

    # Write node.env WRITE-ONCE for the identity fields (never a mutable self-claim
    # thereafter). If node.env already pins MACHINE_KEY_FP we keep it; we always
    # refresh the (non-identity) transport config.
    local existing_mkey=""
    [ -f "${reg_dir}/node.env" ] && existing_mkey="$(grep -E '^MACHINE_KEY_FP=' "${reg_dir}/node.env" 2>/dev/null | head -1 | cut -d= -f2-)"
    [ -n "${existing_mkey}" ] && mkey="${existing_mkey}"
    {
        echo "# device-registry node identity + BFF transport (Layer-B). MACHINE_KEY_FP"
        echo "# and MESH_ID are BAKED self-identity, NOT self-claimed at SSH time."
        echo "MACHINE_KEY_FP=${mkey}"
        echo "MESH_ID=${mesh_id}"
        echo "BFF_EXPORT_URL=${bff_url}"
        echo "BFF_CLIENT_CERT=${bff_cert}"
        echo "BFF_CLIENT_KEY=${bff_key}"
        echo "BFF_CA=${bff_ca}"
    } > "${reg_dir}/node.env"
    chmod 0644 "${reg_dir}/node.env"
    [ -n "${mkey}" ] || warn "device-registry: MACHINE_KEY_FP still EMPTY (not baked, no tailscale fp) — lookup will fail-closed deny until pinned"
    [ -n "${mesh_id}" ] || warn "device-registry: MESH_ID empty — sync + mesh guard will fail-closed"
    log "device-registry: wrote node.env (machine_key_fp=${mkey:-<unset>} mesh=${mesh_id:-<unset>})"

    # ── BAKED registry public verifying key (key-USB custody) ──────────────────
    # Copy the public half the node verifies the signed export against. NEVER the
    # advertised publicKey field. Source = KEYS/device-registry/registry-pub.ed25519.
    # Absent => the node fail-closes (denies all but break-glass) until baked.
    if [ -f "${BASE}/device-registry/registry-pub.ed25519" ] \
            && [ -s "${BASE}/device-registry/registry-pub.ed25519" ]; then
        cp -f "${BASE}/device-registry/registry-pub.ed25519" "${reg_dir}/registry-pub.ed25519"
        chmod 0644 "${reg_dir}/registry-pub.ed25519"
        stage_registry_pq_pub "${reg_dir}"
        log "device-registry: installed BAKED registry public key (export verified against THIS key)"
    else
        warn "device-registry: KEYS/device-registry/registry-pub.ed25519 ABSENT/empty — Layer-B fail-closes (deny all but break-glass) until the public half is baked onto the key-USB"
    fi

    # ── Prime the cache (empty => fail-closed until first verified sync) ────────
    # We do NOT seed any export here: an empty cache means the lookup denies (the
    # bootstrap path is the #66-baked admin key, valid until the gate flips). The
    # last-good-generation starts unset (first sync of any gen>=0 is accepted).
    [ -f "${cache_dir}/last-good-generation" ] || : > /dev/null

    # ── Enable the sync service (boot oneshot) + 60s cron (convergence floor) ──
    if [ -f /etc/init.d/hugmesh-device-registry-sync ]; then
        rc-update add hugmesh-device-registry-sync default 2>/dev/null \
            && log "device-registry: enabled hugmesh-device-registry-sync (boot sync)" \
            || warn "device-registry: rc-update add hugmesh-device-registry-sync failed"
    else
        warn "device-registry: init.d/hugmesh-device-registry-sync not baked — no boot sync"
    fi
    if [ -f "${reg_dir}/cron-device-registry-sync" ]; then
        cp -f "${reg_dir}/cron-device-registry-sync" /etc/cron.d/hugmesh-device-registry-sync
        chmod 0644 /etc/cron.d/hugmesh-device-registry-sync
        log "device-registry: installed 60s sync cron (convergence floor)"
    else
        warn "device-registry: cron drop-in not baked at ${reg_dir} — no 60s convergence poll"
    fi
    # The admin Network page's Local view (hugmesh-generator#1575): this node's interfaces
    # and a short ping to its gateway / admin-bff host, every 60 s, over the same node.env
    # and mTLS identity. Telemetry only and fail-soft (no BFF => it logs and exits 0).
    if [ -f "${reg_dir}/cron-network-report" ] && [ -x /usr/sbin/hugmesh-network-report ]; then
        cp -f "${reg_dir}/cron-network-report" /etc/cron.d/hugmesh-network-report
        chmod 0644 /etc/cron.d/hugmesh-network-report
        log "device-registry: installed the 60s network link report cron"
    else
        warn "device-registry: hugmesh-network-report not baked — the admin Network page shows no Local data for this node"
    fi

    # Kick a first sync NOW (best-effort): if the BFF is already reachable this
    # immediately verifies + flips the enforcement gate; otherwise it keeps the
    # (empty) cache and the node stays in bootstrap (no brick).
    if [ -x /usr/sbin/hugmesh-device-registry-sync ]; then
        /usr/sbin/hugmesh-device-registry-sync 2>/dev/null || true
    fi

    # ── One-shot LIVENESS self-report (machine_key_fp AUTO-CAPTURE, reconciliation) ─
    # Announce this node's baked MACHINE_KEY_FP + hostname/mesh to the BFF's
    # mTLS-gated /bff/internal/device-enrollment/self-report (NO JWT, NO authorizing
    # data) so a superadmin can cross-check the node's self-claim against headscale
    # when picking from the PENDING list. RECONCILIATION TELEMETRY ONLY — it confers
    # no access (the trust gate is headscale + the superadmin assignment) and is
    # fail-soft: an unreachable BFF / missing cert is a no-op (NEVER blocks boot,
    # NEVER affects Layer-B SSH enforcement). admin-bff #68 (ships dark / advisory).
    if [ -x /usr/sbin/hugmesh-device-enrollment-report ]; then
        /usr/sbin/hugmesh-device-enrollment-report 2>/dev/null || true
    else
        warn "device-registry: /usr/sbin/hugmesh-device-enrollment-report missing from image (no liveness self-report; pending pick-list relies on headscale only)"
    fi
}

# ── Device-license registry — LAYER A (headscale tailnet ACL) ──────
# CENTRALIZED: wire the signed-export-driven headscale policy renderer + the
# server-forced-tag pass + the boot/cron sync ONLY on the headscale CONTROL (pki)
# node — the one node that holds the headscale socket + binary + DB. This is the
# SECOND enforcement layer off the SAME signed export Layer-B consumes (Layer-A is
# ADVISORY on the SSH source until OIDC users land; Layer-B is the load-bearing
# host boundary). The mesh-join flow (preauth key, self-applied tag:hugmesh) is
# UNTOUCHED; only the ACL/SSH plane headscale enforces is re-architected.
#
# Called from provision_tailscale's control-node branch (AFTER the control node
# has joined its own tailnet, so the socket + mesh are up), gated on
# `have headscale` && .headscale.enabled==true.
#
# It (a) stages /etc/hugmesh/registry/node.env transport reuse — the SAME file
# layout Layer-B reads (BFF_EXPORT_URL/CERT/KEY/CA + MESH_ID) PLUS a Layer-A-only
# TS_SSH_USER (the node-local privileged ssh account the generated ssh `users`
# list opens AS); (b) copies the BAKED registry-pub.ed25519 (REUSE Layer-B's
# baked key — never re-bake); (c) enables hugmesh-policy-sync + installs the
# 60s cron; (d) kicks one best-effort gen-headscale-policy.sh. FAIL-SOFT: a
# missing piece leaves the node on the baked bootstrap policy (no mesh outage).
provision_headscale_policy_sync() {
    have headscale || return 0
    [ "$(jqm '.headscale.enabled // false')" = "true" ] || return 0

    local reg_dir=/etc/hugmesh/registry
    local cache_dir=/var/lib/hugmesh/headscale-policy
    mkdir -p "${reg_dir}" "${cache_dir}"
    chmod 0700 "${cache_dir}" 2>/dev/null || true   # control-node-only; root reads

    # ── node.env (SHARED layout with Layer-B; Layer-A adds TS_SSH_USER) ─────────
    # On a SUPERADMIN/core control node, provision_device_registry returns early
    # and does NOT write node.env, so Layer-A writes it here. If Layer-B already
    # wrote one (an ADMIN control node — atypical), we PRESERVE its identity
    # fields and only ensure MESH_ID / TS_SSH_USER / the BFF transport are set.
    local mesh_id bff_url bff_cert bff_key bff_ca ssh_user
    mesh_id="$(jqm '.device_registry.mesh_id // ""')"
    { [ -z "${mesh_id}" ] || [ "${mesh_id}" = "null" ]; } && mesh_id="$(jqm '.mesh.id // ""')"
    { [ -z "${mesh_id}" ] || [ "${mesh_id}" = "null" ]; } && [ -f "${BASE}/device-registry/mesh_id" ] \
        && mesh_id="$(tr -d '[:space:]' < "${BASE}/device-registry/mesh_id" 2>/dev/null)"
    bff_url="$(jqm '.device_registry.bff_export_url // ""')"
    bff_cert="$(jqm '.device_registry.bff_client_cert // ""')"
    bff_key="$(jqm '.device_registry.bff_client_key // ""')"
    bff_ca="$(jqm '.device_registry.bff_ca // "/etc/hugmesh/pki/ca-chain.crt"')"
    ssh_user="$(resolve_ssh_user)"   # the LOCAL privileged unix account (NOT the operator)

    # Preserve an existing MACHINE_KEY_FP line if Layer-B already wrote node.env.
    local existing_mkey="" existing_line=""
    if [ -f "${reg_dir}/node.env" ]; then
        existing_line="$(grep -E '^MACHINE_KEY_FP=' "${reg_dir}/node.env" 2>/dev/null | head -1)"
        existing_mkey="${existing_line#MACHINE_KEY_FP=}"
    fi
    {
        echo "# device-registry node identity + BFF transport. Shared layout with"
        echo "# Layer-B (hugmesh-device-registry-sync) + Layer-A (gen-headscale-policy.sh)."
        echo "# MACHINE_KEY_FP / MESH_ID are BAKED self-identity, never self-claimed."
        echo "MACHINE_KEY_FP=${existing_mkey}"
        echo "MESH_ID=${mesh_id}"
        echo "BFF_EXPORT_URL=${bff_url}"
        echo "BFF_CLIENT_CERT=${bff_cert}"
        echo "BFF_CLIENT_KEY=${bff_key}"
        echo "BFF_CA=${bff_ca}"
        echo "# TS_SSH_USER (Layer-A): the node-local privileged unix account the"
        echo "# generated headscale ssh 'users' list opens a session AS (NOT the operator)."
        echo "TS_SSH_USER=${ssh_user}"
    } > "${reg_dir}/node.env"
    chmod 0644 "${reg_dir}/node.env"
    [ -n "${mesh_id}" ] || warn "policy-sync: MESH_ID empty — Layer-A sync + mesh guard will fail-closed (keep bootstrap policy)"
    log "policy-sync: wrote node.env (mesh=${mesh_id:-<unset>} ssh_user=${ssh_user})"

    # ── BAKED registry public verifying key (REUSE Layer-B's key-USB custody) ───
    if [ ! -s "${reg_dir}/registry-pub.ed25519" ] \
            && [ -f "${BASE}/device-registry/registry-pub.ed25519" ] \
            && [ -s "${BASE}/device-registry/registry-pub.ed25519" ]; then
        cp -f "${BASE}/device-registry/registry-pub.ed25519" "${reg_dir}/registry-pub.ed25519"
        chmod 0644 "${reg_dir}/registry-pub.ed25519"
        stage_registry_pq_pub "${reg_dir}"
        log "policy-sync: installed BAKED registry public key (Layer-A verifies the export against THIS key)"
    elif [ ! -s "${reg_dir}/registry-pub.ed25519" ]; then
        warn "policy-sync: registry-pub.ed25519 ABSENT — Layer-A fail-closes (keeps bootstrap policy) until the public half is baked onto the key-USB"
    fi

    # Sanity: the renderer + forcetags + template must be baked into the image.
    [ -x /usr/sbin/gen-headscale-policy.sh ] \
        || warn "policy-sync: /usr/sbin/gen-headscale-policy.sh missing from image (no Layer-A render; staying on bootstrap policy)"
    [ -x /usr/sbin/hugmesh-headscale-forcetags ] \
        || warn "policy-sync: /usr/sbin/hugmesh-headscale-forcetags missing (server-forced dst tags NOT applied; generated edges won't match)"
    [ -r /etc/headscale/policy.hujson.tmpl ] \
        || warn "policy-sync: /etc/headscale/policy.hujson.tmpl missing (renderer has no template; staying on bootstrap policy)"

    # ── Enable the boot sync service + 60s cron (convergence floor) ─────────────
    if [ -f /etc/init.d/hugmesh-policy-sync ]; then
        rc-update add hugmesh-policy-sync default 2>/dev/null \
            && log "policy-sync: enabled hugmesh-policy-sync (boot render+apply)" \
            || warn "policy-sync: rc-update add hugmesh-policy-sync failed"
    else
        warn "policy-sync: init.d/hugmesh-policy-sync not baked — no boot sync"
    fi
    if [ -f "${reg_dir}/cron-policy-sync" ]; then
        cp -f "${reg_dir}/cron-policy-sync" /etc/cron.d/hugmesh-policy-sync
        chmod 0644 /etc/cron.d/hugmesh-policy-sync
        log "policy-sync: installed 60s render cron (convergence floor)"
    else
        warn "policy-sync: cron drop-in not baked at ${reg_dir} — no 60s convergence poll"
    fi

    # Kick a first render NOW (best-effort): if the BFF is already reachable this
    # renders + applies the generated default-deny policy + forces server tags;
    # otherwise it KEEPS the baked bootstrap policy (no mesh outage, fail-closed).
    if [ -x /usr/sbin/gen-headscale-policy.sh ]; then
        /usr/sbin/gen-headscale-policy.sh 2>/dev/null || true
    fi
}

# ── Kubernetes ─────────────────────────────────────────────────────
# Node labels from the KEYS stick (.hugmesh.node_labels) handed to the KUBELET, so
# the node registers WITH them. Before this, the only code that applied those labels
# was the `kubectl label` in provision_hugmesh(), which needs
# /etc/kubernetes/admin.conf — a file only a control plane has. A worker (backend,
# frontend, backend-gpu, edge-ai) joined with no labels at all, so the GPU tier
# (nvidia-device-plugin DaemonSet, edge-ai, owncast, tube, games, media-poisoner,
# every one pinned to hugmesh.net/compute=gpu) could never schedule onto it.
#
# How it reaches the kubelet: openrc-run sources /etc/conf.d/kubelet before
# /etc/init.d/kubelet, and the init script appends ${KUBELET_EXTRA_ARGS} to the
# kubelet command line. This is written BEFORE kubeadm runs, because `kubeadm
# join`/`init` restarts the kubelet and the kubelet applies --node-labels only when
# it first registers the node.
#
# Each key and value is checked against the Kubernetes label syntax (this file is
# sourced as shell, so nothing outside [A-Za-z0-9._/-] may reach it). Keys in the
# kubernetes.io / k8s.io namespaces are NOT passed: the kubelet refuses to start
# when --node-labels carries one outside its small allowed set ("unknown
# 'kubernetes.io' or 'k8s.io' labels specified with --node-labels"), which would
# leave the node unable to join. Those stay with the control-plane kubectl path.
KUBELET_CONFD="${KUBELET_CONFD:-/etc/conf.d/kubelet}"
_KUBELET_LABELS_TAG="# hugmesh keys-provision: node labels from KEYS .hugmesh.node_labels"
_stage_kubelet_node_labels() {
    local raw kv k v name prefix ok_labels="" conf="${KUBELET_CONFD}" tmp
    local re_name='^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$'
    local re_prefix='^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$'
    local re_value='^([A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?)?$'
    raw="$(jq -r '.hugmesh.node_labels // {} | to_entries[] | "\(.key)=\(.value)"' "${MANIFEST}" 2>/dev/null)" || raw=""
    while IFS= read -r kv; do
        [ -n "${kv}" ] || continue
        k="${kv%%=*}"; v="${kv#*=}"
        case "${k}" in
            */*) prefix="${k%/*}"; name="${k##*/}" ;;
            *)   prefix="";        name="${k}" ;;
        esac
        if ! [[ "${name}" =~ ${re_name} ]] \
           || { [ -n "${prefix}" ] && { [ "${#prefix}" -gt 253 ] || ! [[ "${prefix}" =~ ${re_prefix} ]]; }; } \
           || ! [[ "${v}" =~ ${re_value} ]]; then
            warn "node label '${k}' is not a valid Kubernetes label (or its value is not) — NOT passed to the kubelet"
            continue
        fi
        case "${prefix}" in
            kubernetes.io|*.kubernetes.io|k8s.io|*.k8s.io)
                log "node label '${k}' is in a kubernetes.io/k8s.io namespace the kubelet may not set on itself — left for the control-plane kubectl path"
                continue ;;
        esac
        ok_labels="${ok_labels:+${ok_labels},}${k}=${v}"
    done <<< "${raw}"

    mkdir -p "$(dirname "${conf}")"
    tmp="${conf}.hugmesh.$$"
    # Drop only the lines this function wrote before (re-provision), keep the rest.
    if [ -f "${conf}" ]; then
        grep -vF -e "${_KUBELET_LABELS_TAG}" "${conf}" > "${tmp}" || true
    else
        : > "${tmp}"
    fi
    if [ -n "${ok_labels}" ]; then
        printf 'KUBELET_EXTRA_ARGS="${KUBELET_EXTRA_ARGS:+${KUBELET_EXTRA_ARGS} }--node-labels=%s"  %s\n' \
            "${ok_labels}" "${_KUBELET_LABELS_TAG}" >> "${tmp}"
        log "kubelet will register this node with labels: ${ok_labels} (${conf})"
    fi
    mv -f "${tmp}" "${conf}"
}

# Wait until the control plane's API answers, so that the nodes of a new mesh can be
# switched on in any order: the join below is tried once, and `kubeadm init` on the first
# node takes minutes. Bounded, because sshd starts only after keys-provision: a node whose
# control plane never appears must still come up and be reachable. An answer here is not
# trusted for anything; kubeadm checks the CA hash itself.
_wait_for_control_plane() { # HOST:PORT
    local api="$1" max="${KUBEADM_JOIN_WAIT:-900}" step="${KUBEADM_JOIN_WAIT_STEP:-5}" start="${SECONDS}" said=-60 waited
    have curl || return 0
    while ! curl -ksS -o /dev/null -m 4 "https://${api}/healthz" 2>/dev/null; do
        waited=$((SECONDS - start))
        if [ "${waited}" -ge "${max}" ]; then
            warn "the control plane at ${api} did not answer within ${max}s; trying the join anyway"
            return 0
        fi
        if [ $((waited - said)) -ge 60 ]; then
            log "Waiting for the control plane at ${api} (${waited}s of at most ${max}s)"
            said="${waited}"
        fi
        sleep "${step}"
    done
    log "The control plane at ${api} answers"
}

# Shared kubeadm join helper. Workers omit the extra args; additional
# control-plane nodes pass `--control-plane --certificate-key <ck>`.
# Idempotent: a node that already has a kubelet.conf is treated as joined.
_kubeadm_join() {
    local api="$1" token="$2" hash="$3"; shift 3
    local extra=("$@")
    if [ -f /etc/kubernetes/kubelet.conf ]; then
        log "kubelet.conf present — node already joined, skipping kubeadm join"
        return 0
    fi
    if [ -z "${api}" ] || [ -z "${token}" ] || [ -z "${hash}" ]; then
        warn "Incomplete kubernetes.join block (api/token/ca_cert_hash) — cannot join"
        return 1
    fi
    _wait_for_control_plane "${api}"
    log "Running kubeadm join against ${api}${extra:+ (${extra[*]})}"
    if kubeadm join "${api}" --token "${token}" \
            --discovery-token-ca-cert-hash "${hash}" "${extra[@]}"; then
        log "Joined cluster (${api})"
        return 0
    fi
    warn "kubeadm join failed against ${api}"
    return 1
}

# Distribute /etc/kubernetes/admin.conf to root + sudo users (control-plane).
_distribute_kubeconfig() {
    mkdir -p /root/.kube
    cp -f /etc/kubernetes/admin.conf /root/.kube/config 2>/dev/null || return 0
    local f="${BASE}/users.json"; [ -f "${f}" ] || f="${MANIFEST}"
    local n i nm home
    n="$(jq '(.users // []) | length' "${f}" 2>/dev/null || echo 0)"
    for ((i = 0; i < n; i++)); do
        [ "$(jq -r ".users[$i].sudo // false" "${f}")" = "true" ] || continue
        nm="$(jq -r ".users[$i].name" "${f}")"
        home="$(getent passwd "${nm}" | cut -d: -f6)"
        [ -n "${home}" ] || continue
        mkdir -p "${home}/.kube"
        cp -f /etc/kubernetes/admin.conf "${home}/.kube/config"
        chown -R "${nm}:" "${home}/.kube"
    done
}

# Label this control-plane node role=pki and remove the control-plane taint so
# the pki-tier workloads (Vault, Casdoor, Cassandra, headscale) schedule here.
_label_control_plane() {
    local sr; sr="$(jqm '.hugmesh.role // "pki"')"
    KUBECONFIG=/etc/kubernetes/admin.conf kubectl label node "$(hostname)" "hugmesh.net/role=${sr}" --overwrite 2>/dev/null || true
    # The manifests of the pki tier (Vault, Casdoor, the pki gateway, the internal ingress)
    # and bootstrap.sh select hugmesh.net/pki=true, not role=pki. Without it they stay Pending.
    if [ "${sr}" = pki ]; then
        KUBECONFIG=/etc/kubernetes/admin.conf kubectl label node "$(hostname)" "hugmesh.net/pki=true" --overwrite 2>/dev/null || true
    fi
    # NODE-STORAGE: the control-plane (x86 host) holds the cluster disks (/mnt/data,
    # /mnt/usb), so it ALWAYS carries hugmesh.net/local-path=true — the label
    # the local-path-provisioner DaemonSet schedules on. This is FULL BACK-COMPAT: the
    # provisioner runs here exactly as the old Deployment did (it kept its DEFAULT_PATH
    # nodePathMap). A node-storage node ALSO gets this label when its first pool is
    # provisioned (node-agent reconcile, PR6), which is what lets a pool on another node
    # get its own provisioner instance + nodePathMap entry.
    KUBECONFIG=/etc/kubernetes/admin.conf kubectl label node "$(hostname)" "hugmesh.net/local-path=true" --overwrite 2>/dev/null || true
    KUBECONFIG=/etc/kubernetes/admin.conf kubectl taint nodes "$(hostname)" node-role.kubernetes.io/control-plane- 2>/dev/null || true
    log "Control-plane node labelled role=${sr} + local-path=true, control-plane taint removed"
}

# Decide whether THIS control-plane node is the FIRST (bootstrap) CP or an
# ADDITIONAL one joining an existing HA control plane. Robust default: probe the
# stable control-plane endpoint's apiserver healthz over the mesh; if it answers
# the cluster already exists -> additional. Fall back to .kubernetes.bootstrap
# (true => first) when no probe target / curl is available.
_is_first_control_plane() {
    local cpep; cpep="$(resolve_cp_dns_name)"
    if [ -n "${cpep}" ] && have curl; then
        if curl -ksS -m 4 "https://${cpep}:6443/healthz" >/dev/null 2>&1; then
            log "Control-plane endpoint ${cpep}:6443 already healthy — joining as ADDITIONAL control-plane"
            return 1   # not first
        fi
    fi
    # No reachable endpoint: trust the explicit flag.
    # NOTE: read `first` WITHOUT jq's `//` alternative — `//` collapses the
    # boolean literal false to the default, so `.kubernetes.first // "x"` reads
    # first:false as "x". Use an explicit null test instead ("unset" only when
    # the key is truly absent).
    local first; first="$(jqm '.kubernetes.first | if .==null then "unset" else tostring end')"
    # An explicit first=false ALWAYS means "additional CP" — even when the
    # healthz probe failed (MagicDNS not yet converged / first CP briefly
    # unreachable at boot). Honouring it here is critical: falling through to
    # "first" would run `kubeadm init` and start a SECOND split-brain cluster.
    if [ "${first}" = "false" ]; then
        warn "first=false but control-plane endpoint not reachable yet — treating as ADDITIONAL (kubeadm join will retry the endpoint)"
        return 1       # additional
    fi
    [ "${first}" = "true" ] && return 0     # explicit first control plane
    # first unset: bootstrap=true (or anything else with no endpoint up) => first.
    return 0
}

# ── etcd Secret encryption-at-rest config (control-plane) ──────────
# Writes /etc/kubernetes/encryption-config.yaml so the apiserver encrypts Secret
# objects before persisting them to etcd. The kubeadm-config.yaml apiServer
# extraArgs point at this path; it MUST exist before `kubeadm init`/`join` so the
# static apiserver pod can mount it. Key custody (never in git):
#   1. KEYS/kubernetes/encryption-key on the USB stick (shared across control
#      planes so every apiserver decrypts the same etcd) — preferred.
#   2. else mint a fresh 32-byte key here (single-CP / dev) and persist it under
#      /etc/hugmesh so an operator can copy it to additional CPs.
# Provider: aescbc (AES-256-CBC, kube-native, no external KMS). A documented KMS
# path (Vault Transit) is in docs/ENCRYPTION-AT-REST.md. Idempotent: never
# rewrites an existing config (rotating the key would orphan existing Secrets).
ensure_encryption_config() {
    local cfg=/etc/kubernetes/encryption-config.yaml
    [ -f "${cfg}" ] && { log "encryption-config.yaml already present — keeping existing key"; return 0; }
    local key="" ksrc="${BASE}/kubernetes/encryption-key"
    if [ -f "${ksrc}" ]; then
        key="$(tr -d '[:space:]' < "${ksrc}" 2>/dev/null)"
        [ -n "${key}" ] && log "etcd encryption key loaded from KEYS (${ksrc#${BASE}/})"
    fi
    if [ -z "${key}" ] && [ -f /etc/hugmesh/etcd-encryption.key ]; then
        key="$(tr -d '[:space:]' < /etc/hugmesh/etcd-encryption.key 2>/dev/null)"
    fi
    if [ -z "${key}" ]; then
        key="$(head -c 32 /dev/urandom | base64 -w0 2>/dev/null || head -c 32 /dev/urandom | base64 | tr -d '\n')"
        mkdir -p /etc/hugmesh
        printf '%s\n' "${key}" > /etc/hugmesh/etcd-encryption.key
        chmod 0600 /etc/hugmesh/etcd-encryption.key
        warn "minted a fresh etcd Secret-encryption key at /etc/hugmesh/etcd-encryption.key — COPY it to KEYS/kubernetes/encryption-key + every other control plane (or their etcd won't decrypt these Secrets)"
    fi
    mkdir -p /etc/kubernetes
    umask 077
    cat > "${cfg}" <<EOF
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources:
      - secrets
    providers:
      - aescbc:
          keys:
            - name: key1
              secret: ${key}
      # identity LAST so already-written plaintext Secrets are still readable
      # during the migration, then re-encrypted on next write.
      - identity: {}
EOF
    chmod 0600 "${cfg}"
    log "Wrote ${cfg} (aescbc) — apiserver will encrypt etcd Secrets at rest"
}

# On an SELinux image `rc-service` re-executes through run_init, which asks for the password
# of the person logged in, even when root calls it. The administrators a stick creates log in
# by key and may have no password: every restart failed, three failures locked the account
# (pam_faillock), and `kubeadm` run by hand could not start the kubelet. Root is already the
# gate here (sudo decides who gets it), so let root through. The line ships commented out in
# policycoreutils' own file; without that file there is nothing to do.
provision_root_services() {
    local f="${RUN_INIT_PAM:-/etc/pam.d/run_init}"
    [ -f "${f}" ] || return 0
    grep -Eq '^auth[[:space:]]+sufficient[[:space:]]+pam_rootok\.so' "${f}" && return 0
    sed -i -E 's/^#[[:space:]]*(auth[[:space:]]+sufficient[[:space:]]+pam_rootok\.so.*)$/\1/' "${f}"
    if grep -Eq '^auth[[:space:]]+sufficient[[:space:]]+pam_rootok\.so' "${f}"; then
        log "Services: root restarts them without a password prompt (run_init)"
    else
        warn "Services: ${f} has no pam_rootok line to turn on; 'sudo rc-service' will ask for the administrator's password"
    fi
}

# Kubernetes 1.36 added --tls-curve-preferences; an older apiserver would refuse to start on it, so
# it is added here, next to every VersionTLS13 floor, only when kubeadm is new enough. The numbers
# are Go CurveIDs: 4588 X25519MLKEM768, 24 P-384, 25 P-521 (so no X25519 or P-256 alone).
kubeadm_restrict_tls_groups() {
    local cfg="$1" minor
    minor="$(kubeadm version -o short 2>/dev/null | sed -n 's/^v1\.\([0-9]*\)\..*/\1/p')"
    [ "${minor:-0}" -ge 36 ] || return 0
    grep -q 'tls-curve-preferences' "${cfg}" && return 0
    sed -i 's/^\( *\)- name: tls-min-version$/\1- name: tls-curve-preferences\n\1  value: "4588,24,25"\n&/' "${cfg}"
    # etcd has its own flag set and does not know this one.
    sed -i '/^etcd:/,/^[a-zA-Z]/{/tls-curve-preferences/,+1d}' "${cfg}"
}

provision_kubernetes() {
    local role bootstrap cfg
    role="$(jqm '.kubernetes.role // "none"')"
    bootstrap="$(jqm '.kubernetes.bootstrap // false')"
    [ "${role}" = "none" ] || [ -z "${role}" ] && { log "No Kubernetes role set"; return 0; }
    log "Kubernetes role: ${role} (bootstrap=${bootstrap})"

    # Optional kubeadm config override
    cfg="$(jqm '.kubernetes.config_file // ""')"
    [ -n "${cfg}" ] && [ -f "${BASE}/${cfg}" ] \
        && cp -f "${BASE}/${cfg}" /etc/kubernetes/kubeadm-config.yaml \
        && log "Installed kubeadm config from ${cfg}"

    # Pre-generated PKI (shared CA across control-plane nodes)
    local pki
    pki="$(jqm '.kubernetes.pki_dir // ""')"
    if [ -n "${pki}" ] && [ -d "${BASE}/${pki}" ]; then
        mkdir -p /etc/kubernetes/pki
        cp -a "${BASE}/${pki}/." /etc/kubernetes/pki/
        chmod -R go-rwx /etc/kubernetes/pki
        log "Installed Kubernetes PKI from ${pki}"
    fi

    # Modules + sysctl needed regardless of bootstrap
    for m in overlay br_netfilter ip_vs ip_vs_rr ip_vs_wrr ip_vs_sh nf_conntrack vxlan; do
        modprobe "${m}" 2>/dev/null || true
    done
    sysctl --system >/dev/null 2>&1 || true

    # Before any kubeadm run (here, or a manual join when bootstrap=false): kubeadm
    # restarts the kubelet, and the kubelet applies --node-labels only when it first
    # registers the node.
    _stage_kubelet_node_labels

    [ "${bootstrap}" = "true" ] || {
        log "K8s config staged; skipping live bootstrap (set kubernetes.bootstrap=true to run kubeadm)"
        return 0
    }
    have kubeadm || { warn "kubeadm not installed"; return 0; }
    rc-service containerd start 2>/dev/null || true

    case "${role}" in
        control-plane|master|server)
            # etcd Secret encryption-at-rest config MUST exist before the
            # apiserver static pod starts (kubeadm-config apiServer.extraArgs
            # references it). Runs for first AND additional control planes.
            ensure_encryption_config
            # ── HA control plane: FIRST node inits, ADDITIONAL nodes join ──
            if [ -f /etc/kubernetes/admin.conf ]; then
                log "admin.conf present — control-plane already initialised, skipping"
                _distribute_kubeconfig
                _label_control_plane
            elif _is_first_control_plane; then
                # FIRST control plane: init with --upload-certs so additional
                # control-plane nodes can pull the shared certs by cert-key. The
                # kubeadm-config.yaml controlPlaneEndpoint is the stable MagicDNS
                # name (kube-api.<base_domain>) so every later join targets it.
                kubeadm_restrict_tls_groups /etc/kubernetes/kubeadm-config.yaml
                log "Running kubeadm init (first control-plane) --upload-certs"
                if kubeadm init --config /etc/kubernetes/kubeadm-config.yaml --upload-certs; then
                    _distribute_kubeconfig
                    _label_control_plane
                    # Persist fresh join material for additional CPs / workers so
                    # an operator can read it off this node (token + ca hash +
                    # certificate-key) without re-deriving by hand.
                    mkdir -p /etc/hugmesh
                    { kubeadm token create --print-join-command 2>/dev/null; } > /etc/hugmesh/kubeadm-join.cmd
                    local ck
                    ck="$(kubeadm init phase upload-certs --upload-certs 2>/dev/null \
                            | grep -Eo '[0-9a-f]{64}' | tail -1)"
                    [ -n "${ck}" ] && { echo "${ck}" > /etc/hugmesh/kubeadm-certificate-key; chmod 0600 /etc/hugmesh/kubeadm-certificate-key; }
                    chmod 0600 /etc/hugmesh/kubeadm-join.cmd 2>/dev/null || true
                    log "First control plane initialised; join material in /etc/hugmesh/kubeadm-join.cmd"
                else
                    warn "kubeadm init failed — inspect ${LOG}"
                fi
            else
                # ADDITIONAL control plane: join the existing HA control plane.
                local api token hash certkey
                api="$(jqm '.kubernetes.join.api_server // ""')"
                token="$(jqm '.kubernetes.join.token // ""')"
                hash="$(jqm '.kubernetes.join.ca_cert_hash // ""')"
                certkey="$(jqm '.kubernetes.join.certificate_key // ""')"
                # Default the join target to the stable MagicDNS CP endpoint.
                { [ -z "${api}" ] || [ "${api}" = "null" ]; } && api="$(resolve_cp_dns_name):6443"
                if [ -z "${certkey}" ] || [ "${certkey}" = "null" ]; then
                    warn "Additional control-plane requires .kubernetes.join.certificate_key — cannot join"
                else
                    if _kubeadm_join "${api}" "${token}" "${hash}" --control-plane --certificate-key "${certkey}"; then
                        _distribute_kubeconfig
                        _label_control_plane
                    fi
                fi
            fi
            ;;
        worker|node|agent)
            local api token hash
            api="$(jqm '.kubernetes.join.api_server // ""')"
            token="$(jqm '.kubernetes.join.token // ""')"
            hash="$(jqm '.kubernetes.join.ca_cert_hash // ""')"
            # Default the join target to the stable MagicDNS CP endpoint so
            # workers autodiscover the API over the mesh (no baked CP IP needed).
            { [ -z "${api}" ] || [ "${api}" = "null" ]; } && api="$(resolve_cp_dns_name):6443"
            _kubeadm_join "${api}" "${token}" "${hash}"
            ;;
        *)
            warn "Unknown kubernetes.role: ${role}"
            ;;
    esac
}

# ── Mesh VPN membership for cluster workers without an auth key ─────
# Only a running headscale can mint a key, so a new mesh's worker sticks carry none and
# provision_tailscale leaves the client logged out. The cluster vouches for the node
# instead: the worker files its PUBLIC registration key on its own Node object and the
# control node registers it (/usr/sbin/hugmesh-mesh-enroll). Both sides keep running, so
# the order the nodes start in does not matter.
provision_mesh_enroll() {
    local role mode="" login="" user="" up conf="${MESH_ENROLL_CONFD:-/etc/conf.d/hugmesh-mesh-enroll}" akf
    [ -x "${MESH_ENROLL_BIN:-/usr/sbin/hugmesh-mesh-enroll}" ] || return 0
    [ "$(jqm '.tailscale.enabled // false')" = "true" ] || return 0
    [ "$(jqm '.kubernetes.bootstrap // false')" = "true" ] || return 0
    role="$(jqm '.kubernetes.role // ""')"
    up="$(jqm '.tailscale.up_args // ""')"; [ "${up}" != null ] || up=""
    if [ "$(jqm '.headscale.enabled // false')" = "true" ]; then
        mode=approve
        user="$(jqm '.headscale.users[0] // "hugmesh"')"
    else
        case "${role}" in worker|node|agent) ;; *) return 0 ;; esac
        akf="$(jqm '.tailscale.authkey_file // "tailscale/authkey"')"
        [ ! -s "${BASE}/${akf}" ] || return 0      # it joined with its own key
        mode=request
        login="$(jqm '.tailscale.login_server // ""')"
        if [ -z "${login}" ] || [ "${login}" = null ]; then login="$(resolve_control_endpoint)"; fi
        [ -n "${login}" ] || { warn "mesh VPN: no control server is known, this node stays out of the VPN"; return 0; }
        [ "$(jqm '.tailscale.ssh // true')" = false ] || [[ " ${up} " == *" --ssh "* ]] || up="${up:+${up} }--ssh"
    fi
    local safe='^[][A-Za-z0-9:/.,=_@ -]*$'
    if ! [[ "${login}${user}${up}" =~ ${safe} ]]; then
        warn "mesh VPN: a tailscale/headscale setting on the stick has unexpected characters, enrolment not set up"
        return 0
    fi
    mkdir -p "$(dirname "${conf}")"
    printf '# written by keys-provision\nMODE="%s"\nLOGIN="%s"\nMESH_USER="%s"\nUP_ARGS="%s"\n' \
        "${mode}" "${login}" "${user}" "${up}" > "${conf}"
    rc-update add hugmesh-mesh-enroll default 2>/dev/null || true
    # OpenRC made this boot's list before the line above, and "after keys-provision" would
    # wait for the very service that runs this: start it here, without its dependencies.
    rc-service --nodeps hugmesh-mesh-enroll start 2>/dev/null || warn "mesh VPN: hugmesh-mesh-enroll did not start"
    log "mesh VPN: cluster nodes join through the cluster (${mode})"
}

# ── Attached storage (M.2 / NVMe / USB) ────────────────────────────
# Resolve a storage device from a match token: "nvme" | "usb" | /dev/path |
# LABEL=x | UUID=x. For "usb" we skip the KEYS stick itself.
resolve_storage_dev() {
    local m="$1"
    case "${m}" in
        nvme) ls /dev/nvme[0-9]n[0-9] 2>/dev/null | head -1 ;;
        usb)
            local keysdev; keysdev="$(findmnt -no SOURCE "${MOUNT}" 2>/dev/null | sed 's/[0-9]*$//')"
            lsblk -dnp -o NAME,TRAN,TYPE 2>/dev/null | awk '$2=="usb" && $3=="disk"{print $1}' \
                | grep -v "^${keysdev}$" | head -1 ;;
        LABEL=*) blkid -L "${m#LABEL=}" 2>/dev/null ;;
        UUID=*)  blkid -U "${m#UUID=}" 2>/dev/null ;;
        /dev/*)  echo "${m}" ;;
        *)       blkid -L "${m}" 2>/dev/null ;;
    esac
}

# ── LUKS2 encryption-at-rest for attached data partitions ─────────
# Resolve the LUKS passphrase/keyfile (key custody, never in git). Precedence:
#   1. KEYS/secrets/luks.key on the offline USB stick (same custody model as the
#      cluster CA + Vault seal keys) — the Pi5-without-TPM default.
#   2. provision.json .storage.luks_keyfile (a path on the KEYS media).
# Prints the resolved keyfile path to stdout, empty if none found. TPM2 auto-
# unlock is enrolled SEPARATELY (luks_try_tpm2_enroll) so the volume can later
# open with NO keyfile present; the USB keyfile stays the recovery slot.
luks_keyfile() {
    local kf
    kf="$(jqm '.storage.luks_keyfile // ""')"
    { [ -z "${kf}" ] || [ "${kf}" = "null" ]; } && kf="secrets/luks.key"
    [ -f "${BASE}/${kf}" ] && { printf '%s\n' "${BASE}/${kf}"; return 0; }
    [ -f "${BASE}/secrets/luks.key" ] && { printf '%s\n' "${BASE}/secrets/luks.key"; return 0; }
    printf ''
}

# Best-effort TPM2 auto-unlock enrolment so the node unlocks at boot WITHOUT the
# USB key present (x86 + Pi-with-TPM). Tries systemd-cryptenroll first, then
# clevis (tang/tpm2). No-op (and harmless) where no TPM / tool exists — the USB
# keyfile slot remains the unlock path. Idempotent: skips if a token is enrolled.
# Best-effort TPM2 auto-unlock enrolment so the node unlocks at boot WITHOUT the
# USB key present (x86 + Pi-with-TPM). Tries systemd-cryptenroll first, then
# clevis (tang/tpm2). No-op (and harmless) where no TPM / tool exists — the USB
# keyfile slot remains the unlock path. Idempotent: skips if a token is enrolled.
# ALL output is diagnostic (no stdout contract) — callers in a command-subst
# context redirect this to stderr.
luks_try_tpm2_enroll() {
    local part="$1" keyfile="$2"
    [ "$(jqm '.storage.luks_tpm2 // true')" = "true" ] || { log "TPM2 auto-unlock disabled in manifest"; return 0; }
    [ -e /dev/tpmrm0 ] || [ -e /dev/tpm0 ] || { log "No TPM device — keeping USB-keyfile unlock for ${part}"; return 0; }
    if have systemd-cryptenroll; then
        if cryptsetup luksDump "${part}" 2>/dev/null | grep -qi 'systemd-tpm2'; then
            log "TPM2 already enrolled on ${part}"; return 0
        fi
        if PASSWORD="$(cat "${keyfile}")" systemd-cryptenroll --tpm2-device=auto \
                --tpm2-pcrs=7 "${part}" 2>/dev/null; then
            log "Enrolled TPM2 auto-unlock on ${part} (systemd-cryptenroll, PCR7)"; return 0
        fi
        warn "systemd-cryptenroll TPM2 enrolment failed on ${part} — USB keyfile remains the unlock path"
    elif have clevis; then
        if clevis luks bind -d "${part}" tpm2 '{"pcr_ids":"7"}' -k "${keyfile}" 2>/dev/null; then
            log "Bound TPM2 auto-unlock on ${part} (clevis)"; return 0
        fi
        warn "clevis TPM2 bind failed on ${part} — USB keyfile remains the unlock path"
    else
        log "Neither systemd-cryptenroll nor clevis present — USB-keyfile unlock only for ${part}"
    fi
}

# Wrap a raw partition in LUKS2 and open it. STDOUT CONTRACT: emits exactly the
# device the caller should mkfs+mount — the unlocked mapper (/dev/mapper/<name>)
# on success, or the raw partition unchanged on any fallback. ALL diagnostics go
# to STDERR so `dev=$(luks_open_or_format …)` captures only the device path.
# aes-xts-plain64, 512-bit key, sha512/argon2id PBKDF — strong + interoperable.
# Idempotent: an already-LUKS partition is just opened, never re-formatted (so
# re-provisioning never destroys encrypted data). Returns non-zero on fallback.
luks_open_or_format() {
    # $5 (optional) = EXTRA crypttab options appended after the base `luks,
    # tpm2-device=auto` — node-storage passes `nofail` so a removed pool disk
    # DEGRADES the pool rather than blocking the boot. Unset = system-disk
    # behaviour unchanged (no nofail; a missing system disk SHOULD halt the boot).
    local part="$1" name="$2" do_format="$3" keyfile="$4" extra_opts="${5:-}"
    have cryptsetup || { warn "cryptsetup not installed — cannot encrypt ${part}; falling back to PLAINTEXT" >&2; printf '%s\n' "${part}"; return 1; }
    [ -n "${keyfile}" ] || { warn "no LUKS keyfile (KEYS/secrets/luks.key) — cannot encrypt ${part}; falling back to PLAINTEXT" >&2; printf '%s\n' "${part}"; return 1; }
    local mapper="/dev/mapper/${name}"
    if cryptsetup isLuks "${part}" 2>/dev/null; then
        log "${part} is already LUKS — opening as ${name}" >&2
    else
        if [ "${do_format}" != "true" ]; then
            warn "${part} is not LUKS and format=false — refusing to encrypt in place; PLAINTEXT" >&2
            printf '%s\n' "${part}"; return 1
        fi
        log "luksFormat ${part} (LUKS2 aes-xts-plain64, 512-bit, argon2id) — destroying existing data" >&2
        cryptsetup luksFormat --type luks2 --cipher aes-xts-plain64 --key-size 512 \
            --hash sha512 --pbkdf argon2id --batch-mode "${part}" "${keyfile}" \
            || { warn "luksFormat ${part} failed — PLAINTEXT fallback" >&2; printf '%s\n' "${part}"; return 1; }
    fi
    if [ ! -b "${mapper}" ]; then
        cryptsetup open --key-file "${keyfile}" "${part}" "${name}" \
            || { warn "cryptsetup open ${part} failed — PLAINTEXT fallback" >&2; printf '%s\n' "${part}"; return 1; }
    fi
    # Persist a crypttab entry so the volume re-opens on every boot. Key source is
    # the USB keyfile path; TPM2 (if enrolled) unlocks without it. tpm2-device=
    # auto lets systemd try the TPM token first, falling back to the keyfile.
    local puuid; puuid="$(blkid -s UUID -o value "${part}" 2>/dev/null)"
    if [ -n "${puuid}" ] && { [ ! -f /etc/crypttab ] || ! grep -q "${name}" /etc/crypttab; }; then
        # Base options + any caller extras (node-storage appends `nofail`).
        local cryptopts="luks,tpm2-device=auto"
        [ -n "${extra_opts}" ] && cryptopts="${cryptopts},${extra_opts}"
        printf '%s UUID=%s /etc/hugmesh/luks/%s.key %s\n' \
            "${name}" "${puuid}" "${name}" "${cryptopts}" >> /etc/crypttab
        # Install the recovery keyfile off the read-only USB into a 0600 root path
        # so crypttab can read it at boot (TPM2 unlock makes it a fallback only).
        install -Dm0600 "${keyfile}" "/etc/hugmesh/luks/${name}.key" 2>/dev/null || true
        log "Added ${name} to /etc/crypttab (UUID=${puuid}, TPM2-or-keyfile unlock)" >&2
    fi
    luks_try_tpm2_enroll "${part}" "${keyfile}" >&2
    printf '%s\n' "${mapper}"
}

provision_storage() {
    # ── NODE-STORAGE pool mode ──────────────────────────────────────────────
    # `provision_storage --pool` (re-run by the node-agent reconcile, PR6)
    # provisions ONLY the device(s) carrying a `pool:{}` marker — the ADDITIONAL
    # storage an operator attached + registered — and SKIPS the cluster/system
    # disks. Calling it with no argument is the FIRST-BOOT path: it provisions
    # ALL .storage.devices[] exactly as before (system disks AND any pool disks
    # baked into the manifest). The function is otherwise VERBATIM — a registered
    # pool disk is just a new .storage.devices[] element with `pool:{}` set; the
    # ONLY behavioural change is `,nofail` on a pool's crypttab/fstab so a removed
    # pool disk DEGRADES the pool, never blocks the boot.
    local only_pool=false
    [ "${1:-}" = "--pool" ] && only_pool=true

    jqe '.storage.devices' || return 0
    local n i
    n="$(jqm '.storage.devices | length')"
    if [ "${only_pool}" = "true" ]; then
        log "Reconciling node-storage pool device(s) only (--pool)"
    else
        log "Configuring ${n} attached storage device(s)"
    fi
    for ((i = 0; i < n; i++)); do
        local match fs fmt mp opts label dev part uuid usefor encrypt luksname blkdev is_pool
        match="$(jqm ".storage.devices[$i].match")"
        fs="$(jqm ".storage.devices[$i].filesystem // \"ext4\"")"
        fmt="$(jqm ".storage.devices[$i].format // false")"
        mp="$(jqm ".storage.devices[$i].mountpoint")"
        opts="$(jqm ".storage.devices[$i].options // \"defaults,noatime\"")"
        label="$(jqm ".storage.devices[$i].label // \"\"")"
        # FAIL-CLOSED validation of manifest-sourced fields that reach root sinks:
        #  - fs selects the `mkfs.<fs>` binary and the `parted mkpart` fs-type -> restrict
        #    to a filesystem-name charset so it cannot name an unexpected binary.
        #  - mp (mountpoint) + opts (mount options) are written whitespace-delimited into
        #    /etc/fstab and passed to `mount`; a space/newline would shift columns or
        #    inject an extra fstab line. Skip (do not format/mount) a malformed device.
        if [[ ! "${fs}" =~ ^[a-z0-9]+$ ]]; then
            warn "storage[$i]: filesystem '${fs}' is not a valid fs name ([a-z0-9]) — skipping device"; continue
        fi
        if [ -n "${mp}" ] && [[ ! "${mp}" =~ ^/[A-Za-z0-9._/-]*$ ]]; then
            warn "storage[$i]: mountpoint '${mp}' is not a safe absolute path — skipping device"; continue
        fi
        if [[ ! "${opts}" =~ ^[A-Za-z0-9=,.:_@/+-]+$ ]]; then
            warn "storage[$i]: mount options '${opts}' contain unsafe characters — skipping device"; continue
        fi
        usefor="$(jqm ".storage.devices[$i].use_for // [] | join(\" \")")"
        # NODE-STORAGE: a device with a `pool` object is an attached, registered
        # storage pool (node-pinned local-path space) — NOT a system/cluster disk.
        is_pool=false
        jqe ".storage.devices[$i].pool" && is_pool=true
        # In --pool mode skip non-pool (system) disks; on first boot do everything.
        if [ "${only_pool}" = "true" ] && [ "${is_pool}" != "true" ]; then continue; fi
        # Encryption-at-rest (LUKS2). Default ON: cluster data partitions (the
        # disks that back PVCs + relocated containerd/kubelet/Vault state) are
        # encrypted unless a device explicitly opts out with encrypt:false.
        encrypt="$(jqm ".storage.devices[$i].encrypt // true")"
        luksname="$(jqm ".storage.devices[$i].luks_name // \"\"")"
        { [ -z "${luksname}" ] || [ "${luksname}" = "null" ]; } && luksname="cryptdata${i}"

        dev="$(resolve_storage_dev "${match}")"
        [ -n "${dev}" ] && [ -b "${dev}" ] || { warn "storage[$i]: no device for match '${match}'"; continue; }
        [ -n "${mp}" ] || { warn "storage[$i]: no mountpoint"; continue; }
        log "storage[$i]: ${match} -> ${dev}  mount ${mp} (${fs}, format=${fmt}, encrypt=${encrypt})"

        if [ "${fmt}" = "true" ]; then
            warn "Formatting ${dev} as ${fs} (single GPT partition) — destroying existing data"
            wipefs -a "${dev}" 2>/dev/null || true
            parted -s "${dev}" mklabel gpt
            parted -s "${dev}" mkpart primary "${fs}" 1MiB 100%
            sleep 1; partprobe "${dev}" 2>/dev/null || true; sleep 1
        fi
        if [[ "${dev}" =~ [0-9]$ ]]; then part="${dev}p1"; else part="${dev}1"; fi
        [ -b "${part}" ] || part="${dev}"   # whole-disk fs fallback

        # ── Encryption-at-rest: wrap the partition in LUKS2 before mkfs ──
        # blkdev becomes the device we mkfs + mount (the /dev/mapper/<name> when
        # encrypted, else the raw partition). On any failure luks_open_or_format
        # echoes the raw partition and returns non-zero -> documented plaintext
        # fallback so the node still boots (logged as a WARNING).
        blkdev="${part}"
        if [ "${encrypt}" = "true" ]; then
            local kf; kf="$(luks_keyfile)"
            # NODE-STORAGE: a pool disk gets `nofail` in crypttab so a removed pool
            # disk DEGRADES the pool, never blocks the boot.
            local crypt_extra=""
            [ "${is_pool}" = "true" ] && crypt_extra="nofail"
            blkdev="$(luks_open_or_format "${part}" "${luksname}" "${fmt}" "${kf}" "${crypt_extra}")" || \
                warn "storage[$i]: encryption unavailable — ${part} mounted PLAINTEXT (see docs/ENCRYPTION-AT-REST.md)"
        fi

        if [ "${fmt}" = "true" ]; then
            "mkfs.${fs}" ${label:+-L "${label}"} -F "${blkdev}" 2>/dev/null || "mkfs.${fs}" "${blkdev}"
        fi

        mkdir -p "${mp}"
        mount -o "${opts}" "${blkdev}" "${mp}" || { warn "mount ${blkdev} failed"; continue; }
        # fstab references the unlocked mapper by its UUID for encrypted volumes
        # (crypttab opens it first), or the raw partition UUID for plaintext.
        # NODE-STORAGE: append `,nofail` to a pool's fstab options so a removed pool
        # disk DEGRADES the pool rather than dropping the node to an emergency shell.
        local fstab_opts="${opts}"
        if [ "${is_pool}" = "true" ] && [[ ",${fstab_opts}," != *",nofail,"* ]]; then
            fstab_opts="${fstab_opts},nofail"
        fi
        uuid="$(blkid -s UUID -o value "${blkdev}" 2>/dev/null)"
        if [ -n "${uuid}" ] && ! grep -q "${uuid}" /etc/fstab; then
            printf 'UUID=%s  %s  %s  %s  0 2\n' "${uuid}" "${mp}" "${fs}" "${fstab_opts}" >> /etc/fstab
            if [ "${is_pool}" = "true" ]; then
                log "Added node-storage pool ${mp} to /etc/fstab (UUID=${uuid}, nofail)"
            else
                log "Added ${mp} to /etc/fstab (UUID=${uuid})"
            fi
        fi

        # Relocate service data directories onto the attached storage.
        for svc in ${usefor}; do
            local src
            case "${svc}" in
                containerd) src=/var/lib/containerd ;;
                kubelet)    src=/var/lib/kubelet ;;
                rancher|k3s) src=/var/lib/rancher ;;
                *) warn "use_for '${svc}' unknown"; continue ;;
            esac
            rc-service "${svc}" stop 2>/dev/null || true
            mkdir -p "${mp}/${svc}"
            if [ -d "${src}" ] && [ ! -L "${src}" ]; then
                cp -a "${src}/." "${mp}/${svc}/" 2>/dev/null || true
                rm -rf "${src}"
            fi
            ln -sfn "${mp}/${svc}" "${src}"
            log "Relocated ${src} -> ${mp}/${svc}"
        done
    done
}

# ── NODE-STORAGE reconcile — enable the pull agent (boot oneshot + 60s cron) ──
# The pull-half twin of the device-registry sync (hugmesh-device-registry-sync):
# ANY mesh node may host an attached + registered storage pool (SUPERADMIN- and
# ADMIN-owned alike — see docs/NODE-STORAGE.md's ownership matrix), so the agent
# is enabled on EVERY mesh node and is INERT by CONTENT, not by absence: without
# node.env it exits 0 keeping cache, and an unknown node fp gets the EMPTY signed
# body and provisions NOTHING. Mirrors provision_device_registry's enable idiom
# (rc-update boot oneshot + the builder-staged cron placed into /etc/cron.d) and
# its missing-binary warn pattern (additive: a stale image without the baked
# agent just never reconciles pools — it never bricks the boot).
provision_node_storage() {
    local reg_dir=/etc/hugmesh/registry
    local cache_dir=/var/lib/hugmesh/node-storage
    mkdir -p "${cache_dir}"

    # The agent + its verify lib are BAKED into the image rootfs by the builders.
    [ -x /usr/sbin/hugmesh-node-storage-reconcile ] \
        || warn "node-storage: /usr/sbin/hugmesh-node-storage-reconcile missing from image (pools never reconcile until baked)"
    [ -r /usr/lib/hugmesh/storage-verify.sh ] \
        || warn "node-storage: /usr/lib/hugmesh/storage-verify.sh missing from image (verify unavailable — agent keeps last-good cache)"

    # ── Enable the reconcile service (boot oneshot) + 60s cron (convergence floor) ──
    if [ -f /etc/init.d/hugmesh-node-storage-reconcile ]; then
        rc-update add hugmesh-node-storage-reconcile default 2>/dev/null \
            && log "node-storage: enabled hugmesh-node-storage-reconcile (boot reconcile)" \
            || warn "node-storage: rc-update add hugmesh-node-storage-reconcile failed"
    else
        warn "node-storage: init.d/hugmesh-node-storage-reconcile not baked — no boot reconcile"
    fi
    if [ -f "${reg_dir}/cron-node-storage-reconcile" ]; then
        cp -f "${reg_dir}/cron-node-storage-reconcile" /etc/cron.d/hugmesh-node-storage-reconcile
        chmod 0644 /etc/cron.d/hugmesh-node-storage-reconcile
        log "node-storage: installed 60s reconcile cron (convergence floor)"
    else
        warn "node-storage: cron drop-in not baked at ${reg_dir} — no 60s convergence poll"
    fi
}

# ── NODE-STORAGE pool reconcile — the `--pool` ENTRY POINT ────────────────────
# main() dispatches here on `keys-provision --pool`, which is what the reconcile
# agent (/usr/sbin/hugmesh-node-storage-reconcile, step 5b) actually runs on every
# 60s convergence tick.
#
# IT USED TO REACH NOTHING. The agent ran `bash provision.sh --pool`, main() ignored
# its argv entirely, and on a running node — where the DONE marker exists and the
# KEYS USB is long gone — main() logged "Already provisioned. Skipping.", failed
# find_and_mount and `return 0`ed before a single line of storage work. Every string
# a grep could look for (--pool, provision_storage, the pool marker) was present and
# correct; a registered pool was simply never provisioned on any node, ever. The one
# case where it did NOT return early was worse: with a KEYS stick still inserted it
# would have run the WHOLE first-boot flow (users, network, kubeadm, …) and then
# called provision_storage with NO argument, i.e. against the USB's manifest and
# across the SYSTEM disks — the opposite of a pool-only reconcile.
#
# So the pool path is its own entry point, and it does exactly and only pool work:
#   * NO KEYS media, NO DONE marker, NO first-boot steps, NO cleanup/umount;
#   * the manifest is the agent's pool-manifest (HUGMESH_PROVISION_MANIFEST, the
#     variable the agent already exports), never the USB's provision.json;
#   * provision_storage --pool then skips every device without a `pool:{}` marker,
#     so a system disk can never be touched from here.
# Absent/unreadable manifest = clean no-op 0 (the agent runs this every 60s on nodes
# that have no pool at all).
NODE_STORAGE_POOL_MANIFEST_DEFAULT="/var/lib/hugmesh/node-storage/pool-manifest.json"
provision_storage_pool() {
    local pm="${HUGMESH_PROVISION_MANIFEST:-${NODE_STORAGE_POOL_MANIFEST_DEFAULT}}"
    log "=== keys-provision --pool (node-storage reconcile) ==="
    if [ ! -r "${pm}" ]; then
        log "node-storage: no pool manifest at ${pm} — nothing to reconcile"
        return 0
    fi
    # The manifest path is the only thing the caller controls; it must be an absolute
    # path to a regular file (the agent writes one under its own cache dir). A
    # relative/exotic value is a bug in the caller, not something to guess at.
    case "${pm}" in
        /*) : ;;
        *)  warn "node-storage: pool manifest '${pm}' is not an absolute path — refusing"; return 1 ;;
    esac
    [ -f "${pm}" ] || { warn "node-storage: pool manifest '${pm}' is not a regular file — refusing"; return 1; }
    MANIFEST="${pm}"
    log "node-storage: reconciling pools from ${MANIFEST}"
    provision_storage --pool
    log "=== keys-provision --pool complete ==="
    return 0
}

# ── This node's own Wi-Fi / VPN from the stick (--wifi-delivery usb, --vpn-delivery usb) ──
# KEYS/network/{wifi.conf,wifi.psk,vpn.conf} -> /etc/hugmesh/network-keys (0700, files 0600), then
# hugmesh-net-provision applies it. A COPY, because the stick is unmounted when this script ends;
# hugmesh-net-provision reads that directory before the baked one, so the stick wins.
provision_node_network() {
    local src="${BASE}/network" dst="${NODE_NETWORK_KEYS_DIR:-/etc/hugmesh/network-keys}" np="${NET_PROVISION:-/usr/sbin/hugmesh-net-provision}" f n=0
    [ -f "${src}/wifi.conf" ] || [ -f "${src}/vpn.conf" ] || return 0
    if [ ! -x "${np}" ]; then
        warn "node network: KEYS/network/ is on the stick but this image has no hugmesh-net-provision (build it with a --wifi-*/--vpn-* option) — ignored"
        return 0
    fi
    ( umask 077; rm -rf "${dst}"; mkdir -p "${dst}" ) || { warn "node network: could not create ${dst}"; return 0; }
    for f in wifi.conf wifi.psk vpn.conf; do
        [ -f "${src}/${f}" ] || continue
        ( umask 077; cp "${src}/${f}" "${dst}/${f}" ) && chmod 0600 "${dst}/${f}" && n=$((n + 1))
    done
    log "node network: ${n} file(s) taken from KEYS/network/"
    "${np}" || warn "node network: hugmesh-net-provision reported a problem (see above)"
    # NetworkManager is already running on this boot, and the mesh join below needs the link.
    if [ -f "${dst}/wifi.conf" ] && have nmcli; then
        timeout 45 nmcli -w 40 connection up hugmesh-wifi >/dev/null 2>&1 \
            || warn "node network: Wi-Fi is configured but did not connect yet; NetworkManager keeps trying"
    fi
}

# ── Egress VPN — provider configs (per-domain, own-domain-only, 0600) ──
# Installs the provider-downloaded VPN configs (ProtonVPN WireGuard `.conf`
# FIRST-CLASS; OpenVPN `.ovpn` fallback) the egress-VPN OpenRC service
# (hugmesh-egress-vpn, a DEFAULT-OFF optional service) uses for OUTGOING /
# egress traffic on PUBLIC-facing flows (coturn UDP, made-public services, and —
# only on explicit assignment — akkoma/matrix federation). The tailnet control
# plane + cluster-internal traffic stay DIRECT (split-tunnel; see PR2 runner).
#
# SECRETS OFF-GIT, PER-DOMAIN, OWN-DOMAIN-ONLY (defence-in-depth, mirrors the
# device-registry tenant scoping): the configs ride the key-USB under
# KEYS/vpn/<domain>/ and this reads ONLY the node's OWN domain's directory — a
# config staged under another tenant's domain is NEVER installed here. The node's
# own domain is .egress_vpn.domain else .hugmesh.cluster_domain (the brand
# residency provision_hosts already uses). With no own-domain dir (or an empty
# one) NOTHING is installed and the service stays stopped (fail-closed: public
# flows fall back to the Squid egress-proxy / direct, never leak — see PR2).
#
# This function does NOT start the service (default-off optional service; the
# OpenRC service + split-tunnel runner ship in PR2, the signed-reconcile flip in
# PR5). It only stages the own-domain configs 0600 root-owned into
# /etc/hugmesh/vpn/ and points active.conf at the first config so a manually-
# started service has something to bring up. The runtime UI path delivers a
# config via a K8s Secret (ESO) instead; this is the key-USB delivery path.
provision_vpn() {
    local vpn_etc=/etc/hugmesh/vpn
    # Resolve the node's OWN domain (residency). Precedence: explicit
    # .egress_vpn.domain, else the brand .hugmesh.cluster_domain.
    local dom
    dom="$(jqm '.egress_vpn.domain // ""')"
    { [ -z "${dom}" ] || [ "${dom}" = "null" ]; } && dom="$(jqm '.hugmesh.cluster_domain // ""')"
    if [ -z "${dom}" ] || [ "${dom}" = "null" ]; then
        log "egress-vpn: no node domain (.egress_vpn.domain / .hugmesh.cluster_domain) — skipping (service stays off)"
        return 0
    fi

    # OWN-DOMAIN-ONLY: read strictly KEYS/vpn/<own-domain>/. A config under any
    # other tenant's directory is invisible to this node (per-domain isolation).
    local src="${BASE}/vpn/${dom}"
    if [ ! -d "${src}" ]; then
        log "egress-vpn: no KEYS/vpn/${dom}/ on the key-USB — skipping (service stays off; public egress falls back to the Squid proxy / direct)"
        return 0
    fi

    mkdir -p "${vpn_etc}"
    # 0700 dir, root-only: the .conf/.ovpn carry the private VPN key (secret).
    chmod 0700 "${vpn_etc}" 2>/dev/null || true

    local installed=0 first=""
    local f base
    # WireGuard .conf FIRST (first-class), then OpenVPN .ovpn (fallback). The first
    # WireGuard config installed becomes active.conf; only if none exists does the
    # first .ovpn become active.conf.
    for f in "${src}/"*.conf; do
        [ -f "${f}" ] || continue
        base="$(basename "${f}")"
        cp -f "${f}" "${vpn_etc}/${base}"
        chmod 0600 "${vpn_etc}/${base}"; chown root:root "${vpn_etc}/${base}" 2>/dev/null || true
        installed=$((installed + 1))
        [ -z "${first}" ] && first="${base}"
        log "egress-vpn: installed ${vpn_etc}/${base} (WireGuard, domain ${dom}, mode 0600)"
    done
    for f in "${src}/"*.ovpn; do
        [ -f "${f}" ] || continue
        base="$(basename "${f}")"
        cp -f "${f}" "${vpn_etc}/${base}"
        chmod 0600 "${vpn_etc}/${base}"; chown root:root "${vpn_etc}/${base}" 2>/dev/null || true
        installed=$((installed + 1))
        [ -z "${first}" ] && first="${base}"
        log "egress-vpn: installed ${vpn_etc}/${base} (OpenVPN, domain ${dom}, mode 0600)"
    done

    if [ "${installed}" -eq 0 ]; then
        log "egress-vpn: KEYS/vpn/${dom}/ present but carries no *.conf / *.ovpn — skipping (service stays off)"
        return 0
    fi

    # Point active.conf at the first config (a WireGuard .conf wins over an .ovpn)
    # so a manually-started service / first-boot has something to bring up. The
    # signed reconcile (PR5) or the runtime UI path re-points active.conf later.
    if [ -n "${first}" ] && [ ! -e "${vpn_etc}/active.conf" ]; then
        ln -sfn "${vpn_etc}/${first}" "${vpn_etc}/active.conf"
        log "egress-vpn: active.conf -> ${first}"
    fi

    # DEFAULT-OFF optional service: we do NOT rc-update add / start it here. The
    # operator (or the optional-services gate, PR6) enables it; PR5's reconcile
    # flips it on per assignment.
    log "egress-vpn: staged ${installed} config(s) for domain ${dom} (service NOT started — default-off optional service)"
}

# ── "Go live when ready" provider tokens (#1201) ───────────────────────────────────
# A domain opted into "Go live when ready" at build time may need a provider secret (a
# Cloudflare tunnel token, a DuckDNS / Cloudflare-DDNS API token). The Studio writes it
# onto the KEYS stick of each role that can be the public edge, as
# KEYS/go-live/<domain>.token — never into an image. This installs each one root-only
# under /etc/hugmesh/go-live-tokens/ (0700 dir, 0600 files), where
# hugmesh-go-live-at-ready hands it to `hugmesh-go-live plan --token-file`; the driver
# then stores it where the provider reads it. No KEYS/go-live/ = nothing to do.
provision_go_live_tokens() {
    local src="${BASE}/go-live" dest=/etc/hugmesh/go-live-tokens f name dom n=0
    [ -d "${src}" ] || return 0
    mkdir -p "${dest}" && chmod 0700 "${dest}" 2>/dev/null || true
    for f in "${src}/"*.token; do
        [ -f "${f}" ] || continue
        name="$(basename "${f}")"; dom="${name%.token}"
        if ! [[ "${dom}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
            warn "go-live: ignoring KEYS/go-live/${name} (not <domain>.token)"; continue
        fi
        ( umask 077; cp -f "${f}" "${dest}/${name}" ) || { warn "go-live: could not install the token for ${dom}"; continue; }
        chmod 0600 "${dest}/${name}"; chown root:root "${dest}/${name}" 2>/dev/null || true
        n=$((n + 1))
        log "go-live: installed the provider token for ${dom} (0600; value not logged)"
    done
    [ "${n}" -gt 0 ] || log "go-live: KEYS/go-live/ carries no <domain>.token — nothing installed"
    return 0
}

# ── Node report credential (#748): this device's own client for the report channel ──
# gen-provision-keys.sh mints, per device, a Casdoor client id + secret for the node
# report endpoints (ROLE_NODE_REPORT only, hugmesh-admin-bff-api#232) and puts them on the
# stick under KEYS/node-report/. Here: the secret goes to
# /etc/hugmesh/registry/node-report-secret (0600, root), and node.env gets the three keys
# hugmesh-node-report-token reads (NODE_REPORT_TOKEN_URL, NODE_REPORT_CLIENT_ID,
# NODE_REPORT_CLIENT_SECRET_FILE). Runs AFTER every node.env writer (Layer-A policy sync,
# device-registry, domain-registry rewrite the whole file) and only REPLACES its own three
# lines, so their lines survive. No KEYS/node-report/ (an older stick): nothing changes,
# and the reports keep their legacy credential. The secret is never logged.
provision_node_report_credential() {
    local src="${BASE}/node-report" reg_dir=/etc/hugmesh/registry
    local dest="${reg_dir}/node-report-secret" cid url env_f tmp
    [ -d "${src}" ] || { log "node-report: KEYS/node-report/ absent — reports keep their legacy credential"; return 0; }
    cid="$(tr -d '[:space:]' < "${src}/client_id" 2>/dev/null)"
    url="$(tr -d '[:space:]' < "${src}/token_url" 2>/dev/null)"
    if ! [[ "${cid}" =~ ^node-report-[a-z0-9-]+$ ]]; then
        warn "node-report: KEYS/node-report/client_id missing or malformed — not installed"
        return 0
    fi
    if [ ! -s "${src}/client_secret" ]; then
        warn "node-report: KEYS/node-report/client_secret missing — not installed"
        return 0
    fi
    if [ -n "${url}" ] && ! [[ "${url}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9/._-]*$ ]]; then
        warn "node-report: KEYS/node-report/token_url is not an https URL — leaving it empty"
        url=""
    fi
    mkdir -p "${reg_dir}"
    ( umask 077; cp -f "${src}/client_secret" "${dest}" ) || { warn "node-report: could not install the secret"; return 0; }
    chmod 0600 "${dest}"; chown root:root "${dest}" 2>/dev/null || true
    env_f="${reg_dir}/node.env"
    tmp="$(mktemp "${reg_dir}/.node.env.XXXXXX")" || { warn "node-report: could not update node.env"; return 0; }
    {
        [ -f "${env_f}" ] && grep -vE '^(NODE_REPORT_TOKEN_URL|NODE_REPORT_CLIENT_ID|NODE_REPORT_CLIENT_SECRET_FILE)=' "${env_f}"
        echo "NODE_REPORT_TOKEN_URL=${url}"
        echo "NODE_REPORT_CLIENT_ID=${cid}"
        echo "NODE_REPORT_CLIENT_SECRET_FILE=${dest}"
    } > "${tmp}"
    chmod 0644 "${tmp}" && mv -f "${tmp}" "${env_f}"
    log "node-report: installed the report client ${cid} (secret 0600; value not logged)${url:+ — token from ${url}}"
    [ -n "${url}" ] || warn "node-report: no token URL (the stick was made without a CLUSTER_DOMAIN) — reports keep their legacy credential"
    return 0
}

# ── Domain-registry -> brand-repo bridge (#4): enable the signed-export reconcile ──
# The bridge ingests the signed #118 cross-domain domain-registry export and emits a
# per-domain CA + per-brand GitOps repo into a node-local staging dir. It is a
# DEFAULT-OFF optional service, gated THREE ways (all must hold to act):
#   (1) it is only ENABLED here when .domain_registry.enabled == true in the manifest
#       (the provision-time equivalent of the `domain-registry-bridge` optional-service
#       selector); absent/false => the baked agent stays un-linked + un-cr-on'd (INERT);
#   (2) it verifies the export against the BAKED registry-pub.ed25519 (Layer-B's key,
#       REUSED — never re-baked here); a placeholder/absent key fail-closes (no emit);
#   (3) absent BFF transport (URL/mTLS certs in node.env) it keeps cache + emits nothing.
# This hook NEVER generates or copies a signing key — it asserts the existing
# registry-pub.ed25519 (staged by provision_device_registry / the builders) is present
# and wires the boot oneshot + 60s cron. It writes node.env's BFF transport if the
# manifest carries it (mirroring provision_device_registry), reusing the SAME keys.
provision_domain_registry() {
    local reg_dir=/etc/hugmesh/registry
    local cache_dir=/var/lib/hugmesh/domain-registry

    # (1) Optional-service gate: only enable on an explicit manifest opt-in.
    local enabled; enabled="$(jqm '.domain_registry.enabled // false')"
    if [ "${enabled}" != "true" ]; then
        log "domain-registry: .domain_registry.enabled != true — NOT enabling the bridge (baked agent stays inert; default-off optional service)"
        return 0
    fi

    log "domain-registry: .domain_registry.enabled=true — enabling the signed-export bridge (fail-closed; emits NOTHING without a real key + transport)"
    mkdir -p "${reg_dir}" "${cache_dir}" 2>/dev/null || true

    # The agent + verify lib are BAKED by the builders (gated on the optional service).
    # Sanity-check (additive: a stale image without them just stays inert, never bricks).
    [ -x /usr/sbin/hugmesh-domain-reconcile ] \
        || warn "domain-registry: /usr/sbin/hugmesh-domain-reconcile missing from image (no bridge; nothing emitted)"
    [ -r /usr/lib/hugmesh/domain-verify.sh ] \
        || warn "domain-registry: /usr/lib/hugmesh/domain-verify.sh missing from image (verify unavailable)"

    # (2) Assert the BAKED registry public verifying key is present (REUSED from Layer-B
    # — provision_device_registry / the builders stage it). NEVER generate or copy a new
    # key here. Absent/placeholder => the bridge fail-closes (emits nothing) until the
    # real public half is on the key-USB.
    if [ ! -s "${reg_dir}/registry-pub.ed25519" ]; then
        if [ -f "${BASE}/device-registry/registry-pub.ed25519" ] \
                && [ -s "${BASE}/device-registry/registry-pub.ed25519" ]; then
            cp -f "${BASE}/device-registry/registry-pub.ed25519" "${reg_dir}/registry-pub.ed25519"
            chmod 0644 "${reg_dir}/registry-pub.ed25519"
            stage_registry_pq_pub "${reg_dir}"
            log "domain-registry: staged the REUSED registry-pub.ed25519 (Layer-B key; export verified against THIS key)"
        else
            warn "domain-registry: registry-pub.ed25519 ABSENT/placeholder — bridge fail-closes (emits nothing) until the public half is baked onto the key-USB"
        fi
    fi

    # (3) BFF /export transport (the SUPERADMIN-equivalent in-cluster mTLS identity).
    # Reuse the SAME node.env the device-registry bridge uses; if it already exists
    # (provision_device_registry ran), we leave its transport fields intact. Only seed
    # node.env here if it is absent AND the manifest carries domain-registry transport.
    if [ ! -f "${reg_dir}/node.env" ]; then
        local mkey bff_url bff_cert bff_key bff_ca
        mkey="$(jqm '.domain_registry.machine_key_fp // ""')"
        { [ -z "${mkey}" ] || [ "${mkey}" = "null" ]; } && [ -f "${BASE}/device-registry/machine_key_fp" ] \
            && mkey="$(tr -d '[:space:]' < "${BASE}/device-registry/machine_key_fp" 2>/dev/null)"
        bff_url="$(jqm '.domain_registry.bff_export_url // ""')"
        bff_cert="$(jqm '.domain_registry.bff_client_cert // ""')"
        bff_key="$(jqm '.domain_registry.bff_client_key // ""')"
        bff_ca="$(jqm '.domain_registry.bff_ca // "/etc/hugmesh/pki/ca-chain.crt"')"
        {
            echo "# domain-registry bridge node identity + BFF transport (#4). MACHINE_KEY_FP is"
            echo "# the ?node= PROVENANCE param only; the export body is the full cross-domain set."
            echo "MACHINE_KEY_FP=${mkey}"
            echo "BFF_EXPORT_URL=${bff_url}"
            echo "BFF_CLIENT_CERT=${bff_cert}"
            echo "BFF_CLIENT_KEY=${bff_key}"
            echo "BFF_CA=${bff_ca}"
        } > "${reg_dir}/node.env"
        chmod 0644 "${reg_dir}/node.env"
        log "domain-registry: wrote node.env (machine_key_fp=${mkey:-<unset>})"
    fi

    # Enable the boot oneshot + 60s cron (convergence floor). The builders' optional-
    # service gate already linked the runlevel symlink + cron when selected; this is
    # belt-and-suspenders for a manifest-driven enable on a selected image.
    if [ -f /etc/init.d/hugmesh-domain-reconcile ]; then
        rc-update add hugmesh-domain-reconcile default 2>/dev/null \
            && log "domain-registry: enabled hugmesh-domain-reconcile (boot reconcile)" \
            || warn "domain-registry: rc-update add hugmesh-domain-reconcile failed"
    else
        warn "domain-registry: init.d/hugmesh-domain-reconcile not baked — no boot reconcile (was domain-registry-bridge selected at build?)"
    fi
    if [ -f "${reg_dir}/cron-domain-reconcile" ]; then
        cp -f "${reg_dir}/cron-domain-reconcile" /etc/cron.d/hugmesh-domain-reconcile
        chmod 0644 /etc/cron.d/hugmesh-domain-reconcile
        log "domain-registry: installed 60s reconcile cron (convergence floor)"
    fi
}

# ── Desktop app governance (client desktops: laptop / chromebook / desktop) ──
# Renders the baked desktop-governance config TEMPLATES into their live system
# locations at first boot, parameterized on the node's OWN domain. Three legs,
# all DEFAULT-DENY / ships-dark:
#   1. Plasma Discover / Flatpak -> the admin-bff registry remote at
#      https://api.<domain>/bff/desktop/registry/ ; Flathub + every other default
#      backend removed; EMPTY until a domain admin curates apps (discover role).
#   2. polkit sudo gate: NO static sudoers; sudo (admin polkit actions) ONLY for
#      the `desktop-sudo` group, which the desktop-sudo mapper populates from the
#      JWKS-VERIFIED `desktop-sudo` OIDC claim/role for this domain (admin-bff
#      sudo-grant drives the claim; IdP revocation drops sudo at the deposited
#      token's expiry, logout drops it within the 60s cron floor).
#   3. SSO bearer forwarded to the registry host so Discover authenticates as the
#      logged-in user (BFF enforces discover-role + domain-lock + enabled-only).
# No admin config => empty store, no user has sudo. This is a no-op on non-client
# (k8s) nodes and a no-op when the templates were not baked.
provision_desktop_governance() {
    local tpl=/etc/hugmesh/desktop-governance
    # Only client desktops carry the baked templates. Absent => not a governed
    # client image (or a cluster node). When NOT baked into the image, fall back
    # to the KEYS-USB copy at KEYS/desktop-governance/ (same delivery idiom as
    # egress-VPN configs / certs / files[]). This keeps the whole feature
    # functional WITHOUT editing the per-arch image builders: an admin drops the
    # desktop-governance templates on the KEYS USB and provisioning renders them.
    if [ ! -d "${tpl}" ]; then
        if [ -d "${BASE}/desktop-governance" ]; then
            tpl="${BASE}/desktop-governance"
            log "desktop-governance: using KEYS-USB templates at ${tpl} (not baked into the image)"
        else
            log "desktop-governance: no templates baked (/etc/hugmesh/desktop-governance) and none on KEYS (desktop-governance/) — skipping (not a governed client desktop)"
            return 0
        fi
    fi

    # Resolve this node's OWN domain. Precedence: manifest .client.primary_domain,
    # else the first line of the baked /etc/hugmesh/domains, else
    # .hugmesh.cluster_domain. This is the domain the registry host + OIDC
    # issuer are parameterized on.
    local dom
    dom="$(jqm '.client.primary_domain // ""')"
    if [ -z "${dom}" ] || [ "${dom}" = "null" ]; then
        [ -r /etc/hugmesh/domains ] && dom="$(grep -m1 -v '^[[:space:]]*$' /etc/hugmesh/domains 2>/dev/null | tr -d '[:space:]')"
    fi
    if [ -z "${dom}" ] || [ "${dom}" = "null" ]; then
        dom="$(jqm '.hugmesh.cluster_domain // ""')"
    fi
    if [ -z "${dom}" ] || [ "${dom}" = "null" ]; then
        warn "desktop-governance: no node domain (.client.primary_domain / /etc/hugmesh/domains / .hugmesh.cluster_domain) — skipping (store stays empty, no sudo granted)"
        return 0
    fi
    # FAIL-CLOSED domain validation. `dom` is interpolated into a sed replacement
    # (and into a URL/issuer); a value containing sed metacharacters (/ & \) or a
    # newline would break or INJECT into the rendered config. A legitimate
    # cluster domain is a hostname: lowercase letters, digits, dot, hyphen only.
    # Anything else => render NOTHING (return 0, ships-dark) rather than emit a
    # corrupted/injected config or grant sudo off a malformed domain. NOTE: a
    # bash `[[ =~ ]]` match anchors the WHOLE string, so an embedded newline (a
    # multi-line injection payload) is rejected here — unlike a `grep` pipe, which
    # would match line-by-line and accept the first valid-looking line.
    if [[ ! "${dom}" =~ ^[a-z0-9.-]+$ ]]; then
        warn "desktop-governance: node domain is not a valid hostname ([a-z0-9.-]) — refusing to render (no config, no sudo granted)"
        return 0
    fi
    log "desktop-governance: provisioning for domain ${dom}"
    # Defense-in-depth: escape sed replacement metacharacters in the (already
    # hostname-validated) domain before interpolation — mirrors the headscale
    # server_url escaping. With the strict regex above this can only ever escape
    # the harmless `.`/`-`, but keeps render_gov injection-proof if the validator
    # is ever loosened.
    local dom_esc; dom_esc="$(printf '%s' "${dom}" | sed 's/[&/\]/\\&/g')"

    # Render a @@CLUSTER_DOMAIN@@ template into a destination, dropping the
    # template's leading comment block is NOT needed (Flatpak/cron/python tolerate #).
    render_gov() {  # $1=src-tmpl  $2=dst  $3=mode
        local src="$1" dst="$2" mode="$3"
        [ -f "${src}" ] || { warn "desktop-governance: template missing: ${src}"; return 1; }
        mkdir -p "$(dirname "${dst}")"
        sed "s/@@CLUSTER_DOMAIN@@/${dom_esc}/g" "${src}" > "${dst}"
        chmod "${mode}" "${dst}" 2>/dev/null || true
        chown root:root "${dst}" 2>/dev/null || true
        log "desktop-governance: rendered ${dst} (mode ${mode})"
    }

    # ── 1. Discover/Flatpak -> BFF registry remote (Flathub OFF) ──────────────
    # Install our remote definition.
    render_gov "${tpl}/flatpak/hugmesh-discover.flatpakrepo.tmpl" \
               /etc/flatpak/remotes.d/hugmesh-discover.flatpakrepo 0644
    # Add/refresh the remote in the system flatpak install (idempotent). Safe if
    # flatpak is not yet installed — we just skip the live add; the .flatpakrepo
    # preset is honored when flatpak/Discover land.
    if have flatpak; then
        flatpak remote-add --system --if-not-exists --no-gpg-verify \
            hugmesh-discover "/etc/flatpak/remotes.d/hugmesh-discover.flatpakrepo" 2>/dev/null \
            && log "desktop-governance: flatpak remote 'hugmesh-discover' added (system)" \
            || warn "desktop-governance: flatpak remote-add returned non-zero (will be honored from the preset)"
        # Flathub + every other default backend OFF — sole source is our registry.
        local rm_name
        if [ -r "${tpl}/flatpak/flathub-disable.conf" ]; then
            while IFS= read -r rm_name; do
                case "${rm_name}" in ''|\#*) continue ;; esac
                flatpak remote-delete --system --force "${rm_name}" 2>/dev/null \
                    && log "desktop-governance: disabled default remote '${rm_name}'" || true
            done < "${tpl}/flatpak/flathub-disable.conf"
        fi
    else
        log "desktop-governance: flatpak not installed — remote preset staged; Flathub-off enforced when flatpak lands"
    fi
    # Also remove any baked/preset Flathub .flatpakrepo files so a fresh flatpak
    # never auto-adds them (covers the preset-file delivery path).
    local rm_name
    if [ -r "${tpl}/flatpak/flathub-disable.conf" ]; then
        while IFS= read -r rm_name; do
            case "${rm_name}" in ''|\#*) continue ;; esac
            rm -f "/etc/flatpak/remotes.d/${rm_name}.flatpakrepo" 2>/dev/null || true
        done < "${tpl}/flatpak/flathub-disable.conf"
    fi

    # ── 2. polkit SSO-claim sudo gate (no static sudoers) ─────────────────────
    render_gov "${tpl}/polkit/49-hugmesh-desktop-sudo.rules" \
               /etc/polkit-1/rules.d/49-hugmesh-desktop-sudo.rules 0644
    # Defense-in-depth: ensure NO static sudo is granted. We do not write a
    # sudoers entry; we also strip a stock `%wheel ALL=(ALL) ALL` if a base image
    # shipped one, so the polkit/SSO path is the only escalation route.
    if [ -f /etc/sudoers ]; then
        sed -i 's/^\(%wheel[[:space:]].*\)$/# \1  # hugmesh: sudo is SSO-claim gated via polkit (desktop-sudo)/' \
            /etc/sudoers 2>/dev/null || true
    fi
    # Belt-and-suspenders: provision_users() already suppresses the per-user
    # static grant on governed images, but strip any pre-existing standing
    # /etc/sudoers.d grant (e.g. left by a base image, a prior un-governed
    # provision run, or hand edits) so the SSO `desktop-sudo` claim is provably
    # the SOLE sudo path. We remove our own 10-<name> grants and disable any
    # other file that hands a non-system account blanket sudo, but leave
    # package-owned drop-ins (e.g. NOPASSWD for service automation) alone unless
    # they grant `ALL=(ALL)`-class root to a login user.
    if [ -d /etc/sudoers.d ]; then
        local sdf base
        for sdf in /etc/sudoers.d/*; do
            [ -f "${sdf}" ] || continue
            base="$(basename "${sdf}")"
            case "${base}" in
                10-*)
                    rm -f "${sdf}" 2>/dev/null \
                        && log "desktop-governance: stripped standing sudoers.d grant ${sdf} (sudo via desktop-sudo SSO claim only)" || true
                    ;;
                README|*.rpmsave|*.rpmnew) : ;;
                *)
                    # Any drop-in that confers `ALL=(ALL[:ALL]) ... ALL` to a
                    # named (non-%group) login user is a standing root grant —
                    # neutralize it (comment out the offending lines).
                    if grep -Eq '^[^#%[:space:]][^[:space:]]*[[:space:]]+ALL=\(ALL(:ALL)?\)' "${sdf}" 2>/dev/null; then
                        sed -i -E 's/^([^#%[:space:]][^[:space:]]*[[:space:]]+ALL=\(ALL(:ALL)?\).*)$/# \1  # hugmesh: sudo is SSO-claim gated (desktop-sudo)/' \
                            "${sdf}" 2>/dev/null \
                            && log "desktop-governance: neutralized standing sudoers.d grant in ${sdf}" || true
                    fi
                    ;;
            esac
        done
    fi

    # ── 3. SSO claim -> desktop-sudo group mapper + bearer forwarder ──────────
    # NOT SSSD: released SSSD's OAuth2 support (`id_provider = idp`, 2.11.0+)
    # speaks only the Keycloak/Entra ID REST APIs via the RFC-8628 device-auth
    # grant and has no token-claim->local-group mapping — it cannot consume the
    # per-domain Casdoor's deposited tokens. The mapper is the honest equivalent:
    # a root cron (60s convergence floor, the hugmesh-domain-reconcile idiom)
    # that VERIFIES each session's deposited token against the issuer JWKS
    # (signature/iss/aud/exp + local-identity binding) and converges local
    # `desktop-sudo` membership to the verified claim set. Default-deny both
    # ways: no valid claim => not in the group (removed if present).
    render_gov "${tpl}/sudo/desktop-sudo-mapper.py.tmpl" \
               /etc/hugmesh/desktop-governance/desktop-sudo-mapper 0700
    render_gov "${tpl}/sudo/cron-desktop-sudo-mapper" \
               /etc/cron.d/hugmesh-desktop-sudo-mapper 0644
    # The local group the mapper converges and polkit gates on. Created empty —
    # membership only ever comes from the mapper's verified claims.
    getent group desktop-sudo >/dev/null 2>&1 || groupadd desktop-sudo 2>/dev/null \
        || warn "desktop-governance: could not create the desktop-sudo group (mapper will retry)"
    # Retire the pre-mapper SSSD conf an earlier provision run may have rendered:
    # its option syntax (`id_provider = oidc`, `oidc_groups_allowlist`) does not
    # exist in any released SSSD, and a leftover conf.d drop-in would break sssd
    # startup if sssd ever landed on the image.
    rm -f /etc/sssd/conf.d/hugmesh-oidc.conf 2>/dev/null || true
    render_gov "${tpl}/discover/bearer-forward.sh.tmpl" \
               "${tpl}/bearer-forward.sh" 0755

    # ── 4. GEN-SSO session-start from the BAKED templates ─────────────────────
    # The desktop builders bake the whole template dir (scripts/_desktop-sso-lib.sh),
    # so the token producer, deposit, session wrapper and XDG autostart no longer
    # depend on a KEYS run[] hook. session-install.sh.tmpl is runnable as shipped
    # (its placeholder sits in a comment), resolves the domain the same way this
    # function does and is idempotent, so a KEYS run[] copy may still run after it.
    if [ -f "${tpl}/autostart/session-install.sh.tmpl" ]; then
        if KEYS_BASE="${BASE}" bash "${tpl}/autostart/session-install.sh.tmpl"; then
            log "desktop-governance: GEN-SSO session-start installed from the baked templates"
        else
            warn "desktop-governance: session-install returned non-zero — session-start not installed (sudo claim stays dark)"
        fi
    fi

    log "desktop-governance: done (domain ${dom}; store empty until admin curates; sudo only for the verified desktop-sudo SSO claim)"
}

# ── Backups (etcd + PostgreSQL) to attached storage and/or network share ──
provision_backup() {
    jqe '.backup' || return 0
    [ "$(jqm '.backup.enabled // false')" = "true" ] || return 0
    log "Configuring backups"
    mkdir -p /etc/hugmesh

    # Mount any configured network shares (by file → fstab) so the backup
    # script can write to them. NFS and CIFS supported.
    # A server that does not answer must not hold up first boot (mount.nfs alone retries
    # for minutes, and the pod network is set up after this).
    local wait="${BACKUP_MOUNT_WAIT:-20}"
    local nfs_srv nfs_exp nfs_mp cifs_unc cifs_mp cifs_cred
    nfs_srv="$(jqm '.backup.nfs.server // ""')"; nfs_exp="$(jqm '.backup.nfs.export // ""')"
    nfs_mp="$(jqm '.backup.nfs.mountpoint // "/mnt/backup-nfs"')"
    if [ -n "${nfs_srv}" ] && [ "${nfs_srv}" != "null" ]; then
        # FAIL-CLOSED: nfs_srv/nfs_exp/mountpoint/options are written whitespace-delimited
        # into an /etc/fstab line; a space or newline would shift columns or inject a
        # rogue mount. Validate each; skip the share (no fstab write) on anything invalid.
        local nfs_opts; nfs_opts="$(jqm '.backup.nfs.options // "rw,soft,_netdev,noatime"')"
        if [[ "${nfs_srv}" =~ ^[A-Za-z0-9._:-]+$ ]] && [[ "${nfs_exp}" =~ ^/[A-Za-z0-9._/-]*$ ]] \
           && [[ "${nfs_mp}" =~ ^/[A-Za-z0-9._/-]+$ ]] && [[ "${nfs_opts}" =~ ^[A-Za-z0-9=,.:_@/+-]+$ ]]; then
            mkdir -p "${nfs_mp}"
            # noauto: hugmesh-backup mounts the share when it needs it. At boot an absent
            # server would keep every start, and sshd with it, waiting for minutes.
            case ",${nfs_opts}," in *,noauto,*) ;; *) nfs_opts+=",noauto" ;; esac
            if ! grep -q "${nfs_mp}" /etc/fstab; then
                printf '%s:%s  %s  nfs  %s  0 0\n' "${nfs_srv}" "${nfs_exp}" "${nfs_mp}" "${nfs_opts}" >> /etc/fstab
            fi
            timeout -k 5 "${wait}" mount "${nfs_mp}" 2>/dev/null || warn "NFS mount ${nfs_mp} deferred to boot"
            log "Configured NFS backup share ${nfs_srv}:${nfs_exp} -> ${nfs_mp}"
        else
            warn "NFS backup share has an invalid server/export/mountpoint/options — skipping (not writing fstab)"
        fi
    fi
    cifs_unc="$(jqm '.backup.cifs.unc // ""')"; cifs_mp="$(jqm '.backup.cifs.mountpoint // "/mnt/backup-cifs"')"
    if [ -n "${cifs_unc}" ] && [ "${cifs_unc}" != "null" ]; then
        cifs_cred="$(jqm '.backup.cifs.credentials_file // ""')"
        [ -n "${cifs_cred}" ] && [ -f "${BASE}/${cifs_cred}" ] && \
            { install -Dm0600 "${BASE}/${cifs_cred}" /etc/hugmesh/cifs.cred; cifs_cred=/etc/hugmesh/cifs.cred; }
        # FAIL-CLOSED: cifs_unc + mountpoint are written whitespace-delimited into an
        # /etc/fstab line; a space or newline would inject a rogue mount. Validate both;
        # skip the share (no fstab write) on anything invalid.
        if [[ "${cifs_unc}" =~ ^//[A-Za-z0-9._$/-]+$ ]] && [[ "${cifs_mp}" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
            mkdir -p "${cifs_mp}"
            if ! grep -q "${cifs_mp}" /etc/fstab; then
                printf '%s  %s  cifs  credentials=%s,_netdev,noauto,uid=0,gid=0,file_mode=0600,dir_mode=0700  0 0\n' \
                    "${cifs_unc}" "${cifs_mp}" "${cifs_cred:-/etc/hugmesh/cifs.cred}" >> /etc/fstab
            fi
            timeout -k 5 "${wait}" mount "${cifs_mp}" 2>/dev/null || warn "CIFS mount ${cifs_mp} deferred to boot"
            log "Configured CIFS backup share ${cifs_unc} -> ${cifs_mp}"
        else
            warn "CIFS backup share UNC '${cifs_unc}' or mountpoint failed validation — skipping (not writing fstab)"
        fi
    fi

    # Write the backup config the hugmesh-backup script reads, straight
    # from the manifest (file-based config).
    jq '.backup' "${MANIFEST}" > /etc/hugmesh/backup.json 2>/dev/null || true

    # Schedule it via cron (cronie reads /etc/cron.d).
    local sched; sched="$(jqm '.backup.schedule // "0 3 * * *"')"
    if [ -x /usr/local/sbin/hugmesh-backup ]; then
        printf '%s root /usr/local/sbin/hugmesh-backup >> /var/log/hugmesh-backup.log 2>&1\n' "${sched}" \
            > /etc/cron.d/hugmesh-backup
        log "Scheduled backups: ${sched}"
    else
        warn "hugmesh-backup not installed in image"
    fi
}

# ── OPT-IN (default-off) host-binary auto-update (binpkg deltas from the binhost) ──
# Bakes the hugmesh-update cron drop-in as ACTIVE PLUMBING on EVERY node + client
# image, but the poller is DEFAULT-OFF: the ABSENCE of any policy means auto-update is
# OFF (fail-safe to off, not to a pull). A superadmin OPTS IN by setting enabled:true
# in the live hugmesh-update-policy ConfigMap (or the manifest's OPTIONAL ".update"
# block, which can also ADJUST cadence/window/reboot/per-target+role staging). Cloned
# from provision_backup()'s by-file + cron.d idiom; cronie reads /etc/cron.d (OpenRC,
# not systemd).
#
# Self-sufficient: the poller is baked at /usr/local/sbin/hugmesh-update by the
# image builders, but if a target's builder did NOT bake it (e.g. a protected
# builder we may not edit), this STAGES the cron drop-in pointing at the SAME path so
# the plumbing is defined for a follow-up bake — provisioning never silently drops it.
# The poller (not provisioning) is the runtime gate, so a node opted in later via the
# ConfigMap still needs this baked cron to fire.
provision_update() {
    local enabled cadence window reboot role board staged
    mkdir -p /etc/hugmesh

    # OPT-IN (default-off): the cron + poller are baked as PLUMBING on every node, but
    # the poller pulls only when the effective policy says enabled:true. enabled
    # defaults to FALSE; the local update.json (tier 2) and the live ConfigMap (tier 3)
    # both default off, so a node does NOTHING until a superadmin opts in.
    # NOTE: do NOT use `// false` here — jq's `//` treats a literal `false` as empty
    # (false // false == false is fine, but true // false == true would mask a raw
    # read); read it raw and default ONLY a null/missing value to false.
    enabled="$(jqm '.update.enabled')"
    [ "${enabled}" = "true" ] || enabled="false"
    cadence="$(jqm '.update.cadence // "0 4 * * *"')"
    window="$(jqm '.update.window // ""')"; [ "${window}" = "null" ] && window=""
    reboot="$(jqm '.update.reboot // "if-needed"')"

    # Per-target / per-role staging override: a maintenance-wave cadence keyed by the
    # node's role (/etc/hugmesh/role) or board tag (frite:<board>) or "client".
    # Mirrors the ConfigMap's .staging map; the most specific match wins.
    role="$(cat /etc/hugmesh/role 2>/dev/null || echo '')"
    board="$(cat /etc/hugmesh/board 2>/dev/null || echo '')"
    if jqe '.update.staging' && [ "$(jqm '.update.staging | length')" != "0" ]; then
        local k
        for k in "${board}" "${role}" client; do
            [ -n "${k}" ] || continue
            staged="$(jqm ".update.staging.\"${k}\" // \"\"")"
            if [ -n "${staged}" ] && [ "${staged}" != "null" ]; then
                cadence="${staged}"; log "update: staging cadence for '${k}' => ${cadence}"; break
            fi
        done
    fi

    # Persist the effective policy as the by-file local config the poller reads
    # (tier 2). The live ConfigMap (tier 3) still wins on a reachable control node.
    if jqe '.update'; then
        jq '.update' "${MANIFEST}" > /etc/hugmesh/update.json 2>/dev/null || true
    else
        # No .update block => write the explicit default-OFF policy so the posture is
        # self-documenting on the node (absence of the block still means OFF / opt-in).
        printf '{"enabled":false,"cadence":"%s","window":"%s","reboot":"%s","staging":{}}\n' \
            "${cadence}" "${window}" "${reboot}" > /etc/hugmesh/update.json
    fi

    # OPT-IN: always bake the cron drop-in as PLUMBING (so a later ConfigMap/local
    # enabled:true actually fires) — the POLLER is the runtime gate and skips unless the
    # effective policy is enabled:true. There is NO provision-time "disable" branch:
    # default-off is enforced by the poller, never by withholding the cron (withholding
    # it would also make runtime opt-in via the ConfigMap impossible).
    if [ -x /usr/local/sbin/hugmesh-update ]; then
        mkdir -p /etc/cron.d
        printf '%s root /usr/local/sbin/hugmesh-update >> /var/log/hugmesh-update.log 2>&1\n' \
            "${cadence}" > /etc/cron.d/hugmesh-update
        chmod 0644 /etc/cron.d/hugmesh-update
        log "auto-update plumbing baked: cadence='${cadence}' window='${window:-any}' reboot=${reboot}; poller is DEFAULT-OFF (opt in via enabled:true). provisioned enabled=${enabled}"
    else
        # Poller not baked into this image (e.g. a builder we could not edit). Stage the
        # cron plumbing so it is defined; the OpenRC oneshot + a follow-up bake install
        # it. The poller still gates default-off at runtime regardless.
        mkdir -p /etc/hugmesh
        printf '%s root /usr/local/sbin/hugmesh-update >> /var/log/hugmesh-update.log 2>&1\n' \
            "${cadence}" > /etc/hugmesh/cron-update.staged
        warn "hugmesh-update poller not baked in this image — staged the cron plumbing at /etc/hugmesh/cron-update.staged (needs a builder bake of /usr/local/sbin/hugmesh-update); poller remains default-off until opted in"
    fi
}

# ── HugMesh GitOps (ArgoCD app-of-apps) — control-plane only ────
provision_hugmesh() {
    local role label
    # Node label hint (hugmesh.net/role / compute) for scheduling.
    label="$(jqm '.hugmesh.node_labels // {} | to_entries | map("\(.key)=\(.value)") | join(",")')"
    if [ -n "${label}" ] && [ "${label}" != "null" ] && [ -f /etc/kubernetes/admin.conf ]; then
        KUBECONFIG=/etc/kubernetes/admin.conf kubectl label node "$(hostname)" ${label//,/ } --overwrite 2>/dev/null || true
        log "Applied node labels: ${label}"
    fi

    [ "$(jqm '.hugmesh.gitops.enabled // false')" = "true" ] || { log "HugMesh GitOps disabled"; return 0; }
    role="$(jqm '.kubernetes.role // "none"')"
    case "${role}" in control-plane|master|server) ;; *) log "Not a control-plane — skipping GitOps bootstrap"; return 0 ;; esac
    [ -f /etc/kubernetes/admin.conf ] || { warn "No kubeconfig yet — run cluster bootstrap after kubeadm init"; return 0; }
    local bs=/var/lib/hugmesh/cluster/bootstrap/bootstrap.sh
    [ -f "${bs}" ] || { warn "GitOps payload not baked into image"; return 0; }

    # ── ArgoCD repository credential token (out-of-band, offline KEYS USB) ──
    # bootstrap.sh registers a k8s Secret (labeled argocd.argoproj.io/
    # secret-type=repository) so ArgoCD can clone the PRIVATE hugmesh-generator
    # GitOps repo; without it every git-path Application fails to sync with
    # "authentication required: Repository not found". The token comes ONLY from
    # the offline KEYS USB (gitops/repo-token, override via
    # .hugmesh.gitops.repo_token_file) — SAME custody as vault/token +
    # certs/cluster-ca.key + luks.key, NEVER git. Read it into a LOCAL (NOT
    # exported into the provisioning environment) and hand it to bootstrap.sh
    # scoped to that ONE invocation as $ARGOCD_REPO_TOKEN — exactly how the far
    # more sensitive Vault root token is kept in a `local` and passed only as a
    # single kubectl arg, so the PAT never leaks into the env of the later
    # provisioning steps (provision_vault/secureboot/run_hooks) or the operator
    # hook scripts they exec. The material is never printed. Absent =>
    # bootstrap.sh fails closed for the private repo (it exits non-zero, which
    # here only warns via the `|| warn` below — it does not abort provisioning).
    local repo_token_file rt argocd_repo_token=""
    repo_token_file="$(jqm '.hugmesh.gitops.repo_token_file // "gitops/repo-token"')"
    rt="${BASE}/${repo_token_file}"
    if [ -f "${rt}" ]; then
        argocd_repo_token="$(tr -d '[:space:]' < "${rt}" 2>/dev/null)"
        if [ -n "${argocd_repo_token}" ]; then
            log "Loaded ArgoCD repo token from KEYS (${rt}), never printed"
        else
            warn "ArgoCD repo token file ${rt} is empty — bootstrap.sh will fail closed for the private GitOps repo"
        fi
    else
        warn "No ArgoCD repo token on KEYS (${repo_token_file}) — bootstrap.sh will fail closed for the private GitOps repo (write a read-only PAT there, same custody as vault/token)"
    fi

    # A site with its own domain keeps its own copy of the cluster settings: the stick
    # names the repository and the branch. Nothing given = the ones baked into the image.
    local gitops_repo gitops_rev
    gitops_repo="$(jqm '.hugmesh.gitops.repo // ""')"; gitops_rev="$(jqm '.hugmesh.gitops.revision // ""')"
    [ "${gitops_repo}" != null ] || gitops_repo=""
    [ "${gitops_rev}" != null ] || gitops_rev=""
    # Both end up in a sed program in bootstrap.sh; a password in the address would be logged.
    if ! [[ "${gitops_repo}" =~ ^(https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._-]+)+)?$ && "${gitops_rev}" =~ ^[A-Za-z0-9._/-]*$ ]]; then
        warn "hugmesh.gitops.repo must be a plain https:// address and .revision a branch, tag or commit: the platform is NOT installed"
        return 0
    fi
    [ -z "${gitops_repo}${gitops_rev}" ] || log "Site settings come from ${gitops_repo:-the default repository} @ ${gitops_rev:-main}"

    log "Bootstrapping ArgoCD + HugMesh app-of-apps"
    # Runs on the first boot only, and downloads from the internet: one hiccup must not
    # leave the cluster without its platform for good. Every step may be repeated.
    local try
    for try in 1 2 3; do
        HUGMESH_GITOPS_REPO="${gitops_repo}" HUGMESH_GITOPS_REV="${gitops_rev}" ARGOCD_REPO_TOKEN="${argocd_repo_token}" KUBECONFIG=/etc/kubernetes/admin.conf bash "${bs}" && return 0
        warn "GitOps bootstrap returned non-zero (attempt ${try} of 3)"
        [ "${try}" = 3 ] || sleep "${GITOPS_RETRY_WAIT:-30}"
    done
    warn "GitOps bootstrap failed: the platform is NOT installed. Run ${bs} on this node with KUBECONFIG=/etc/kubernetes/admin.conf once the cause above is fixed"
}

# ── Image-baked Vault connection facts (--vault-addr at build time; issue #224) ──
# /etc/hugmesh/vault.conf is written by the x86/rpi5 node builders (bake_vault_conf):
# KEY=VALUE, root-owned 0644, address + KV mount + base path and nothing else. It is
# the FALLBACK source for provision_vault() when the KEYS manifest carries no .vault
# block, so a Studio-built node seeds ESO without a hand-authored manifest; a
# manifest block still wins (it is the per-stick override). Read with a strict key
# lookup — never sourced — so a stray line can execute nothing. A plain read loop
# on purpose: no pipe (no SIGPIPE under pipefail) and no sed `{…}` program, which
# tests/scripts/test-eso-provider-refs.sh's brace-reachability model would count
# as shell braces. VAULT_IMAGE_CONF is overridable so tests can point the resolver
# at a fixture.
VAULT_IMAGE_CONF="${VAULT_IMAGE_CONF:-/etc/hugmesh/vault.conf}"
vault_conf_get() {
    # KEY -> VALUE ("" when absent); surrounding double quotes dropped and the ends
    # TRIMMED (the interior is left alone — see below).
    # The case arm already pinned the KEY= prefix, so a plain first-'=' strip is the
    # same value without the nested-quote spelling the ESO brace model misreads.
    local key="$1"
    local line
    local v=""
    local dq='"'
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
            "${key}="*) v="${line#*=}"; break ;;
        esac
    done < "${VAULT_IMAGE_CONF}"
    # TRIM the ends; do NOT strip the interior. `${v//[[:space:]]/}` deleted every
    # space ANYWHERE in the value, so a `VAULT_BASE_PATH=acme corp` line silently
    # became `acmecorp` — a wrong value that reads as a working one — instead of
    # being carried through verbatim and refused by the allowlist upstream. Trim,
    # unquote, trim: a quoted value keeps its own spelling minus the quotes.
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    v="${v#"${dq}"}"; v="${v%"${dq}"}"
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "${v}"
}

# Resolve WHERE the Vault seeding facts come from. Sets VAULT_SRC to "manifest",
# "image" or "" (nothing to seed from) and the vault_* globals from that source:
#   manifest : the .vault block (operator-authored, per stick) — every field, as before;
#   image    : the baked vault.conf — address/mount/base path; the token file is the
#              stick's standard vault/token and enabled follows the address.
resolve_vault_source() {
    VAULT_SRC=""
    vault_address=""; vault_kv_mount="secret"; vault_base_path="hugmesh"
    vault_token_file="vault/token"; vault_install_eso="false"; vault_enabled="false"
    if jqe '.vault'; then
        VAULT_SRC="manifest"
        vault_enabled="$(jqm '.vault.enabled // false')"
        vault_address="$(jqm '.vault.address // ""')"
        vault_kv_mount="$(jqm '.vault.kv_mount // "secret"')"
        vault_base_path="$(jqm '.vault.base_path // "hugmesh"')"
        vault_token_file="$(jqm '.vault.token_file // "vault/token"')"
        vault_install_eso="$(jqm '.vault.install_eso // false')"
        [ "${vault_address}" = "null" ] && vault_address=""
    elif [ -r "${VAULT_IMAGE_CONF}" ]; then
        VAULT_SRC="image"
        vault_address="$(vault_conf_get VAULT_ADDR)"
        vault_kv_mount="$(vault_conf_get VAULT_KV_MOUNT)"
        [ -n "${vault_kv_mount}" ] || vault_kv_mount="secret"
        vault_base_path="$(vault_conf_get VAULT_BASE_PATH)"
        [ -n "${vault_base_path}" ] || vault_base_path="hugmesh"
        [ -n "${vault_address}" ] && vault_enabled="true"
    fi
    return 0
}

# ── Vault / External Secrets (k8s Secrets, online + USB fallback) ──
# Vault is the source of truth; ESO + the ClusterSecretStore/ExternalSecrets
# are deployed by ArgoCD. Here we only seed the bits a fresh cluster needs:
#   * online : the "vault-token" Secret so ESO's ClusterSecretStore can auth.
#   * offline: materialize the workload Secrets directly from KEYS/vault/
#              secrets.json so they exist even with no reachable Vault.
# The connection facts come from the manifest's .vault block or, when the stick
# carries none, from the image-baked vault.conf (resolve_vault_source, #224).
provision_vault() {
    resolve_vault_source
    case "${VAULT_SRC}" in
        "")    log "No .vault block and no image-baked ${VAULT_IMAGE_CONF} — skipping Vault/ESO seeding"; return 0 ;;
        image) log "No .vault block in the manifest — using the image-baked ${VAULT_IMAGE_CONF} (--vault-addr at build time)" ;;
    esac
    [ "${vault_enabled}" = "true" ] || { log "Vault disabled (${VAULT_SRC})"; return 0; }

    [ -f /etc/kubernetes/admin.conf ] || { warn "No kubeconfig yet — skipping Vault/ESO seeding"; return 0; }
    have kubectl || { warn "kubectl not installed — skipping Vault/ESO seeding"; return 0; }
    local kc=/etc/kubernetes/admin.conf

    local address kv_mount base_path token_file install_eso
    address="${vault_address}"
    kv_mount="${vault_kv_mount}"
    base_path="${vault_base_path}"
    token_file="${vault_token_file}"
    install_eso="${vault_install_eso}"
    log "Vault seeding (${VAULT_SRC}): address='${address}' kv_mount=${kv_mount} base_path=${base_path} install_eso=${install_eso}"

    # ── ONLINE: hand ESO a Vault token so its ClusterSecretStore can auth ──
    local tok_path="${BASE}/${token_file}"
    if [ -n "${address}" ] && [ -f "${tok_path}" ]; then
        local token
        token="$(tr -d '[:space:]' < "${tok_path}" 2>/dev/null)"
        if [ -n "${token}" ]; then
            KUBECONFIG="${kc}" kubectl create namespace external-secrets \
                --dry-run=client -o yaml 2>/dev/null | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null \
                || warn "could not ensure namespace external-secrets"
            if KUBECONFIG="${kc}" kubectl create secret generic vault-token \
                    -n external-secrets --from-literal=token="${token}" \
                    --dry-run=client -o yaml 2>/dev/null \
                    | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null; then
                log "Created k8s Secret external-secrets/vault-token for ESO ClusterSecretStore 'hugmesh-vault'"
            else
                warn "failed to create external-secrets/vault-token"
            fi
            # The per-service mTLS generators (manifests/external-secrets/
            # pki-externalsecrets.yaml) run a VaultDynamicSecret IN EACH workload
            # namespace and auth with a 'vault-token' Secret in THAT namespace. Seed
            # it everywhere a generator lives — not just external-secrets — or the
            # <svc>-mtls TLS Secrets never materialize and keystore-enabled gateways
            # cannot start. Namespaces are also created by ArgoCD (CreateNamespace);
            # ensuring them here is idempotent.
            local gen_ns
            for gen_ns in hugmesh-pki hugmesh-backend hugmesh-frontend devops; do
                KUBECONFIG="${kc}" kubectl create namespace "${gen_ns}" \
                    --dry-run=client -o yaml 2>/dev/null | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null \
                    || warn "could not ensure namespace ${gen_ns}"
                # eso-provider-refs: conditional-ok this is the USB path and the token is custody material that only exists on the KEYS stick (vault/token) for an ONLINE Vault address; with no stick and no address there is nothing to seed from, so the guards above are the contract, not an oversight. The offline branch below materializes the workload Secrets directly instead.
                if KUBECONFIG="${kc}" kubectl create secret generic vault-token \
                        -n "${gen_ns}" --from-literal=token="${token}" \
                        --dry-run=client -o yaml 2>/dev/null \
                        | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null; then
                    log "Created k8s Secret ${gen_ns}/vault-token for the per-service mTLS ESO generators"
                else
                    warn "failed to create ${gen_ns}/vault-token"
                fi
            done
        else
            warn "Vault token file ${tok_path} is empty"
        fi
    else
        if [ -z "${address}" ]; then
            log "No Vault address — relying on USB offline secrets bundle"
        else
            log "No Vault token at ${tok_path} — relying on USB offline secrets bundle"
        fi
    fi

    # ── Vault PKI trust anchor: import the cluster CA (cert+key) ──────
    # manifests/vault-pki's init Job mounts a 'cluster-ca' Secret (tls.crt/tls.key)
    # in the vault ns and imports it as pki_int's signing CA, so Vault-issued leaf
    # certs chain to the SAME anchor as the offline gen-keystores.sh truststore.
    # Absent => Vault self-generates a DEV root and cross-service mTLS trust breaks.
    # The CA key comes ONLY from the pki KEYS stick (never git); kubectl reads the
    # files, no key material is printed. Runs regardless of online/offline.
    local ca_crt="${BASE}/certs/cluster-ca.crt" ca_key="${BASE}/certs/cluster-ca.key"
    if [ -f "${ca_crt}" ] && [ -f "${ca_key}" ]; then
        KUBECONFIG="${kc}" kubectl create namespace vault \
            --dry-run=client -o yaml 2>/dev/null | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null \
            || warn "could not ensure namespace vault"
        # eso-provider-refs: conditional-ok the cluster CA cert+key are USB custody material (certs/cluster-ca.{crt,key}) and are never in git; a KEYS stick that does not carry them cannot seed them, and the else branch below says so explicitly rather than pretending the anchor exists.
        if KUBECONFIG="${kc}" kubectl create secret tls cluster-ca \
                -n vault --cert="${ca_crt}" --key="${ca_key}" \
                --dry-run=client -o yaml 2>/dev/null \
                | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null; then
            log "Created k8s Secret vault/cluster-ca (Vault pki_int imports the cluster CA → leaf certs chain to the truststore)"
        else
            warn "failed to create vault/cluster-ca"
        fi
        # ── vault-ca: the PUBLIC cluster CA CERT in every generator namespace ──
        # The persistent Vault serves HTTPS with a cluster-CA-signed listener cert.
        # ESO's per-service VaultDynamicSecret generators (pki-externalsecrets.yaml)
        # + the ClusterSecretStore validate it via caProvider -> a 'vault-ca' Secret
        # (key ca.crt) in their namespace. Only the CERT is published (no CA key) —
        # the cert is public trust material. Seed it alongside the vault-token.
        local ca_ns
        for ca_ns in vault hugmesh-pki hugmesh-backend hugmesh-frontend devops; do
            KUBECONFIG="${kc}" kubectl create namespace "${ca_ns}" \
                --dry-run=client -o yaml 2>/dev/null | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null \
                || warn "could not ensure namespace ${ca_ns}"
            # eso-provider-refs: conditional-ok same custody argument as cluster-ca directly above — this republishes the very cert file that came off the KEYS stick, so it is guarded by the same `[ -f certs/cluster-ca.crt ]` test and cannot be made unconditional without inventing a CA.
            if KUBECONFIG="${kc}" kubectl create secret generic vault-ca \
                    -n "${ca_ns}" --from-file=ca.crt="${ca_crt}" \
                    --dry-run=client -o yaml 2>/dev/null \
                    | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null; then
                log "Created k8s Secret ${ca_ns}/vault-ca (CA cert for Vault HTTPS trust)"
            else
                warn "failed to create ${ca_ns}/vault-ca"
            fi
        done
    else
        log "No cluster CA cert+key on KEYS (certs/cluster-ca.{crt,key}) — Vault pki_int will self-generate a DEV root + a self-signed TLS listener cert"
    fi

    # ── Persistent Vault: auto-unseal key + bootstrap token (offline custody) ──
    # The persistent Vault (manifests/vault, Raft + Shamir seal) auto-unseals on
    # every restart from the `vault-unseal` Secret (key unseal-key); the vault-pki
    # init Job authenticates with the `vault-bootstrap` Secret (key token). BOTH
    # come ONLY from the offline USB KEYS bundle (vault/unseal-key + vault/token) —
    # same custody as the cluster CA + luks.key, NEVER git. kubectl reads the files;
    # no key material is printed. Absent => the operator must run the one-time
    # `vault operator init` and seed these by hand (see keys-template/vault/README).
    local unseal_file="${BASE}/vault/unseal-key" tok_file="${BASE}/${token_file}"
    if [ -f "${unseal_file}" ] || [ -f "${tok_file}" ]; then
        KUBECONFIG="${kc}" kubectl create namespace vault \
            --dry-run=client -o yaml 2>/dev/null | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null \
            || warn "could not ensure namespace vault"
    fi
    if [ -f "${unseal_file}" ]; then
        local unseal_key; unseal_key="$(tr -d '[:space:]' < "${unseal_file}" 2>/dev/null)"
        if [ -n "${unseal_key}" ] && KUBECONFIG="${kc}" kubectl create secret generic vault-unseal \
                -n vault --from-literal=unseal-key="${unseal_key}" \
                --dry-run=client -o yaml 2>/dev/null \
                | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null; then
            log "Created k8s Secret vault/vault-unseal (auto-unseal sidecar unseals Vault on restart)"
        else
            warn "failed to create vault/vault-unseal (empty key or apply error)"
        fi
    else
        log "No Vault unseal key on KEYS (vault/unseal-key) — once Vault runs, set it up with: hugmesh-vault-init (one time)"
    fi
    if [ -f "${tok_file}" ]; then
        local boot_tok; boot_tok="$(tr -d '[:space:]' < "${tok_file}" 2>/dev/null)"
        if [ -n "${boot_tok}" ] && KUBECONFIG="${kc}" kubectl create secret generic vault-bootstrap \
                -n vault --from-literal=token="${boot_tok}" \
                --dry-run=client -o yaml 2>/dev/null \
                | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null; then
            log "Created k8s Secret vault/vault-bootstrap (vault-pki-init authenticates with this token)"
        else
            warn "failed to create vault/vault-bootstrap"
        fi
    fi

    # ── OFFLINE / USB FALLBACK: materialize the workload Secrets directly ──
    # Always attempt this if the bundle exists so the *-auth / casdoor-google
    # Secrets are present even with no reachable Vault.
    local bundle="${BASE}/vault/secrets.json"
    if [ ! -f "${bundle}" ]; then
        log "No offline secrets bundle at ${bundle} — Vault must materialize Secrets via ESO"
        return 0
    fi
    if ! jq -e . "${bundle}" >/dev/null 2>&1; then
        warn "Offline secrets bundle ${bundle} is not valid JSON — skipping"
        return 0
    fi
    log "Materializing k8s Secrets from offline bundle ${bundle} (USB fallback)"

    local ns name
    while IFS= read -r ns; do
        [ -n "${ns}" ] || continue
        KUBECONFIG="${kc}" kubectl create namespace "${ns}" \
            --dry-run=client -o yaml 2>/dev/null | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null \
            || warn "could not ensure namespace ${ns}"

        while IFS= read -r name; do
            [ -n "${name}" ] || continue
            # Build the --from-literal=<k8sKey>=<value> args from the JSON object.
            local args=() k v
            while IFS= read -r k; do
                [ -n "${k}" ] || continue
                v="$(jq -r --arg ns "${ns}" --arg s "${name}" --arg k "${k}" \
                        '.[$ns][$s][$k] // ""' "${bundle}" 2>/dev/null)"
                args+=(--from-literal="${k}=${v}")
            done < <(jq -r --arg ns "${ns}" --arg s "${name}" \
                        '.[$ns][$s] | keys[]' "${bundle}" 2>/dev/null)

            if [ "${#args[@]}" -eq 0 ]; then
                warn "secret ${ns}/${name} has no keys in bundle — skipping"
                continue
            fi
            if KUBECONFIG="${kc}" kubectl create secret generic "${name}" -n "${ns}" \
                    "${args[@]}" --dry-run=client -o yaml 2>/dev/null \
                    | KUBECONFIG="${kc}" kubectl apply -f - 2>/dev/null; then
                log "Applied Secret ${ns}/${name} (${#args[@]} key(s)) from USB"
            else
                warn "failed to apply Secret ${ns}/${name} from USB"
            fi
        done < <(jq -r --arg ns "${ns}" '.[$ns] | keys[]' "${bundle}" 2>/dev/null)
    done < <(jq -r 'keys[]' "${bundle}" 2>/dev/null)
}

# ── User-supplied hooks ────────────────────────────────────────────
provision_run_hooks() {
    jqe '.run' || return 0
    local n i
    n="$(jqm '.run | length')"
    for ((i = 0; i < n; i++)); do
        local s; s="$(jqm ".run[$i]")"
        [ -f "${BASE}/${s}" ] || { warn "run hook missing: ${s}"; continue; }
        log "Running hook ${s}"
        # Copy out of the read-only, noexec KEYS mount so it is executable. NOT into
        # mktemp's default /tmp: both fstabs (specs-rpi5, specs-x86) mount /tmp (and
        # x86 /var/tmp) noexec, so exec'ing a copy there fails "Permission denied" and
        # EVERY run[] hook was silently skipped as "exited non-zero". /run is a tmpfs
        # mounted without noexec on every image; a private 0700 dir keeps the copy
        # unreadable to other users while it runs.
        local hookdir tmp
        hookdir="$(mktemp -d -p /run keys-hook.XXXXXX)" || { warn "hook ${s}: cannot create a private dir under /run"; continue; }
        chmod 0700 "${hookdir}"
        tmp="${hookdir}/$(basename "${s}")"
        cp "${BASE}/${s}" "${tmp}"; chmod 0700 "${tmp}"
        KEYS_BASE="${BASE}" "${tmp}" || warn "hook ${s} exited non-zero"
        rm -rf "${hookdir}"
    done
}

# ── Java truststore + keystores from the USB cert chain ───────────
# Builds a PKCS12 truststore (no Java needed) from the cluster CA / cert chain
# on the KEYS stick, installs the per-service JKS keystores, and (on the
# control-plane) publishes them as k8s Secrets the Java containers mount into
# their JRE. Java IO then trusts the cluster CA: the gateways/Spring services
# run with -Djavax.net.ssl.trustStore pointing at this store.
provision_truststore() {
    local pki=/etc/hugmesh/pki
    local cas=()
    [ -f "${BASE}/certs/cluster-ca.crt" ] && cas+=("${BASE}/certs/cluster-ca.crt")
    for c in "${BASE}/certs/"*.crt; do [ -f "${c}" ] && cas+=("${c}"); done
    [ "${#cas[@]}" -gt 0 ] || { log "No KEYS certs — skipping truststore"; return 0; }
    mkdir -p "${pki}"
    cat "${cas[@]}" > "${pki}/ca-chain.crt"
    # PKCS12 truststore (Java reads it natively: trustStoreType=PKCS12).
    local tspass; tspass="$(openssl rand -hex 16)"
    openssl pkcs12 -export -nokeys -in "${pki}/ca-chain.crt" \
        -out "${pki}/truststore.p12" -passout "pass:${tspass}" -name cluster-ca 2>/dev/null \
        && { echo "${tspass}" > "${pki}/truststore.pass"; chmod 0600 "${pki}/truststore.pass"; \
             log "Built Java truststore ${pki}/truststore.p12 from KEYS cert chain"; }
    # Ship pre-generated JKS truststore + per-service keystores if present.
    [ -d "${BASE}/keystores" ] && { cp -f "${BASE}/keystores/"*.jks "${pki}/" 2>/dev/null || true; \
        log "Installed JKS keystores from KEYS/keystores"; }
    chmod -R go-rwx "${pki}" 2>/dev/null || true

    # Publish to the cluster so Java pods mount it (control-plane only).
    if [ -f /etc/kubernetes/admin.conf ] && have kubectl; then
        KUBECONFIG=/etc/kubernetes/admin.conf kubectl create secret generic hugmesh-truststore \
            -n kube-system --from-file="${pki}/truststore.p12" \
            --dry-run=client -o yaml 2>/dev/null | KUBECONFIG=/etc/kubernetes/admin.conf kubectl apply -f - 2>/dev/null \
            && log "Published truststore as Secret kube-system/hugmesh-truststore" || true
    fi
}

# ── SELinux first-boot setup (load policy on the Pi; relabel; set mode) ──
#
# FAIL-OPEN ONLY FOR IMAGES THAT WERE NEVER BUILT SELINUX-AWARE. An image that
# WAS built selinux-aware — /usr/share/hugmesh/selinux-built, written at build
# time by scripts/_selinux-policy-lib.sh (a base.pp in /usr/share/selinux/* is
# the fallback for images predating that marker) — must end this function with
# a policy actually LOADED in the kernel. When it does not, the failure is
# made VISIBLE instead of "normal": selinux_provision_failed() records the
# reason in ${SELINUX_FAIL_MARKER} and /etc/init.d/selinux-enforce-gate
# refuses to flip the node enforcing while that marker stands. First boot
# itself must still NEVER brick the node, so every path out of
# provision_selinux() returns 0 — degrade loudly, not fatally.
SELINUX_FAIL_MARKER="${STATE_DIR}/selinux-load-failed"

selinux_image_aware() {
    [ -f /usr/share/hugmesh/selinux-built ] && return 0
    ls /usr/share/selinux/*/base.pp >/dev/null 2>&1
}

# The postcondition: is a policy actually loaded in the KERNEL? True when
# selinuxfs exposes a readable policy blob, or getenforce reports a real mode.
# ("Disabled", an unmounted selinuxfs, or no getenforce at all = nothing loaded.)
selinux_policy_loaded() {
    [ -r /sys/fs/selinux/policy ] && return 0
    case "$(getenforce 2>/dev/null)" in
        Enforcing|Permissive) return 0 ;;
    esac
    return 1
}

# selinux_provision_failed <reason> — the only failure exit on an aware image:
# warn loudly + persist the reason where the enforce-gate looks for it.
selinux_provision_failed() {
    warn "SELinux: $*"
    # Callers include a failed root login MAPPING after a good policy load, so this
    # line must not claim the load failed: the reason above says which step it was.
    warn "SELinux: this image was BUILT selinux-aware but first-boot SELinux setup did NOT complete (the step that failed is named above; the policy itself may still have loaded)."
    warn "SELinux: recording ${SELINUX_FAIL_MARKER}; /etc/init.d/selinux-enforce-gate refuses to flip while it exists."
    warn "SELinux: fix the load, then re-provision (KEYS_FORCE=1 or .provision-force) to clear it."
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >> "${SELINUX_FAIL_MARKER}"
}

# selinux_map_root_login <type> — map the root login to __default__'s SELinux user and
# range, so genhomedircon writes a /root line and the relabel below gives /root
# user_home_dir_t. The refpolicy store's seusers names only __default__; with no
# root: line /root labels default_t and local_login_t is denied { search } on it at
# every console login (3 of the 25 boot-path AVCs #863 answered). The x86 and Frite
# builders map it at BUILD time (slx_map_root_login in scripts/_selinux-policy-lib.sh);
# the other ARM images build their store HERE, at first boot, so they map it here
# (#863 refute, blocker 3). Idempotent: an existing root: line is left alone.
# A failed mapping on a selinux-aware image is recorded like a failed load: the
# enforce-gate must not flip a node whose console login enforcing would deny.
selinux_map_root_login() {
    local type="$1" aware="$2" seusers="/etc/selinux/$1/seusers" def seuser range err
    _rootmap_fail() {
        if [ "${aware}" = 1 ]; then selinux_provision_failed "root login mapping: $*"; else warn "SELinux: root login mapping: $*"; fi
    }
    [ -r "${seusers}" ] || { _rootmap_fail "${seusers} missing — /root stays default_t"; return 0; }
    if grep -E '^root:' "${seusers}" >/dev/null; then
        log "SELinux: root login already mapped ($(grep -E '^root:' "${seusers}" | head -1))"
        return 0
    fi
    def="$(grep -E '^__default__:' "${seusers}" | head -1)"
    seuser="$(printf '%s' "${def}" | cut -d: -f2)"; range="$(printf '%s' "${def}" | cut -d: -f3-)"
    [ -n "${seuser}" ] || { _rootmap_fail "${seusers} has no usable __default__ line ('${def}')"; return 0; }
    have semanage || { _rootmap_fail "no semanage on this image (sys-apps/selinux-python) — /root stays default_t"; return 0; }
    log "SELinux: mapping the root login: semanage login -S ${type} -a -s ${seuser} -r ${range:-s0} root"
    err="$(semanage login -S "${type}" -a -s "${seuser}" -r "${range:-s0}" root 2>&1)" \
        || { _rootmap_fail "semanage login failed: $(printf '%s' "${err}" | tr '\n' ' ')"; return 0; }
    grep -E "^root:${seuser}:" "${seusers}" >/dev/null \
        || { _rootmap_fail "${seusers} still has no 'root:${seuser}:' line after semanage"; return 0; }
    log "SELinux: root login mapped to ${seuser} (${range:-s0}); the relabel gives /root user_home_dir_t"
}

# A graphical session needs allow_execmem + allow_execstack (scripts/_selinux-policy-lib.sh
# slx_set_desktop_booleans). x86 and frite persist both at build time; the cross-built Pi image can only
# build its store here. -N: no reload, the store's policy is what the next boot loads.
selinux_desktop_booleans() {
    local type="$1" b err role f="${SELINUX_STORE:-/var/lib/selinux}/$1/active/booleans.local"
    role="$(cat "${NODE_ROLE_FILE:-/etc/hugmesh/role}" 2>/dev/null)"
    case "${role}" in desktop|laptop|chromebook) ;; *) return 0 ;; esac
    # The headless Frite (--desktop none) carries the role "desktop" too: no display server, no exception.
    [ -x "${DISPLAY_SERVER_BIN:-/usr/bin/Xorg}" ] || return 0
    for b in allow_execmem allow_execstack; do
        grep -Eq "^${b}[[:space:]]*=[[:space:]]*(1|true)[[:space:]]*$" "${f}" 2>/dev/null && continue
        have semanage || { warn "SELinux: no semanage — ${b} stays off, and the desktop will not draw under enforcing"; return 0; }
        if err="$(semanage boolean -S "${type}" -N -m -1 "${b}" 2>&1)"; then log "SELinux: ${b}=1 (desktop image)"
        else warn "SELinux: could not set ${b}: $(printf '%s' "${err}" | tr '\n' ' ')"; fi
    done
}

provision_selinux() {
    local aware=0
    selinux_image_aware && aware=1
    # A re-provision starts from a clean slate; every failure below re-records.
    rm -f "${SELINUX_FAIL_MARKER}"
    if [ ! -d /etc/selinux ]; then
        if [ "${aware}" = 1 ]; then
            selinux_provision_failed "/etc/selinux missing on a selinux-aware image (policycoreutils/selinux-base broken?)"
        else
            log "SELinux not installed — skipping"
        fi
        return 0
    fi
    if ! have semodule; then
        if [ "${aware}" = 1 ]; then
            selinux_provision_failed "semodule absent on a selinux-aware image — no policy can be loaded"
        else
            log "semodule absent — skipping SELinux setup"
        fi
        return 0
    fi
    local type mode
    type="$(jqm '.selinux.type // "mcs"')";  [ -n "${type}" ] && [ "${type}" != "null" ] || type=mcs
    mode="$(jqm '.selinux.mode // "permissive"')"; [ -n "${mode}" ] && [ "${mode}" != "null" ] || mode=permissive
    log "SELinux: type=${type} mode=${mode}"

    # Config (start permissive by default so a mislabel never bricks the node).
    cat > /etc/selinux/config <<EOF
SELINUX=${mode}
SELINUXTYPE=${type}
EOF
    # On the cross-built Pi image the policy modules were installed but not
    # loaded (postinst can't run the target semodule). Build/load the store now,
    # natively, then relabel the filesystem.
    if ! ls /etc/selinux/"${type}"/policy/policy.* >/dev/null 2>&1; then
        log "Loading SELinux base policy (${type})"
        semodule -s "${type}" -B 2>/dev/null \
            || semodule -s "${type}" -i /usr/share/selinux/"${type}"/*.pp 2>/dev/null \
            || warn "semodule load failed; node will boot without loaded policy"
    fi
    # ── BEGIN hugmesh node-policy load (pairs with scripts/_selinux-policy-lib.sh) ──
    # The block ABOVE is not enough for the hugmesh modules, and pretending it was
    # is how they nearly shipped unloaded. Two reasons:
    #   1. it only runs when the policy store has NOT been built yet — a native
    #      x86 merge, or a cross merge whose sec-policy postinst ran the host
    #      semodule with `-p ${SYSROOT} -n`, leaves policy.* already present and
    #      the whole block is skipped;
    #   2. inside it, `semodule -B` is tried FIRST. `-B` rebuilds the policy from
    #      the module STORE; the .pp that the build installed into
    #      /usr/share/selinux/<type>/ are PACKAGE files that are not in the store
    #      until `semodule -i` runs, so a successful -B loads none of them.
    # So load exactly the modules THIS image recorded at build time, explicitly,
    # and before the relabel (semodule -i regenerates file_contexts, which
    # setfiles then applies). Manifest-driven, never a blind glob: a stale .pp
    # left in the store by an older build must not be resurrected here.
    # Idempotent — `semodule -i` re-installs an already-installed module.
    #
    # PER-MODULE VISIBILITY (#45). The original form was ONE batched
    # `semodule -i a.pp b.pp ... 2>/dev/null || warn`, so a module that failed
    # to load VANISHED three times over: semodule's own reason went to
    # /dev/null, no per-module verdict existed anywhere, and the boot still
    # scored green (all four 2026-08-14 QEMU runs shipped base-policy-only
    # nodes behind exactly this warn — the README's acknowledged defect).
    # Now:
    #   * the batch is tried first (a semodule transaction is all-or-nothing,
    #     and ONE policy rebuild instead of N is what a TCG first boot can
    #     afford) with stderr CAPTURED into this log;
    #   * on batch failure, each module is retried ALONE, stderr captured per
    #     module, so the exact offender and semodule's own words land here;
    #   * either way the per-module POSTCONDITION is read back from the STORE
    #     (`semodule -l`), not from exit codes, and recorded machine-readably
    #     in ${STATE_DIR}/selinux-modules.status — one "<module> <verdict>"
    #     line each, verdict in: loaded | failed | missing-pp. That file is
    #     the contract tests/qemu/assertions.sh asserts on;
    #   * any non-loaded manifest module records the selinux-load-failed
    #     marker via selinux_provision_failed(), so the enforce-gate refuses
    #     to flip on a node whose policy set is not the one it was built with
    #     (the per-module layer under PR #53's whole-policy postcondition).
    if [ -f /usr/share/hugmesh/selinux-modules.list ]; then
        local hm_mods="" hm_m hm_pp hm_err hm_loaded hm_failed=""
        while read -r hm_m; do
            case "${hm_m}" in ''|'#'*) continue ;; esac
            hm_pp="/usr/share/selinux/${type}/${hm_m}.pp"
            [ -f "${hm_pp}" ] && hm_mods="${hm_mods} ${hm_pp}"
        done < /usr/share/hugmesh/selinux-modules.list
        hm_err="${STATE_DIR}/.semodule.stderr"
        if [ -n "${hm_mods}" ]; then
            log "Loading hugmesh SELinux node-policy modules:${hm_mods}"
            # shellcheck disable=SC2086
            if ! semodule -s "${type}" -i ${hm_mods} 2>"${hm_err}"; then
                warn "batched hugmesh node-policy load failed: $(tr '\n' ' ' < "${hm_err}")"
                warn "retrying per module to isolate the offender(s)"
                for hm_pp in ${hm_mods}; do
                    hm_m="${hm_pp##*/}"; hm_m="${hm_m%.pp}"
                    if semodule -s "${type}" -i "${hm_pp}" 2>"${hm_err}"; then
                        log "  ${hm_m}: loaded"
                    else
                        warn "  ${hm_m}: FAILED to load: $(tr '\n' ' ' < "${hm_err}")"
                    fi
                done
            fi
        else
            warn "selinux-modules.list present but none of its .pp are in /usr/share/selinux/${type} — no hugmesh policy loaded"
        fi
        rm -f "${hm_err}"
        # Per-module postcondition, from the store — the machine-readable
        # marker the QEMU assertions consume. Written on EVERY provision run
        # (a re-provision overwrites), success included: "loaded" lines are
        # what lets an assertion distinguish "all good" from "file predates
        # this layer".
        hm_loaded="$(semodule -s "${type}" -l 2>/dev/null || true)"
        {
            echo "# hugmesh SELinux node-policy per-module load status."
            echo "# Written by provision_selinux() (keys-provision) at every provision run,"
            echo "# derived from 'semodule -s ${type} -l' AFTER the manifest-driven load."
            echo "# Read by tests/qemu/assertions.sh. One '<module> <verdict>' line per"
            echo "# manifest module; verdict: loaded | failed | missing-pp."
            while read -r hm_m; do
                case "${hm_m}" in ''|'#'*) continue ;; esac
                if [ ! -f "/usr/share/selinux/${type}/${hm_m}.pp" ]; then
                    echo "${hm_m} missing-pp"; hm_failed="${hm_failed} ${hm_m}(missing-pp)"
                elif printf '%s\n' "${hm_loaded}" | grep -q "^${hm_m}\b"; then
                    echo "${hm_m} loaded"
                else
                    echo "${hm_m} failed"; hm_failed="${hm_failed} ${hm_m}"
                fi
            done < /usr/share/hugmesh/selinux-modules.list
        } > "${STATE_DIR}/selinux-modules.status"
        if [ -n "${hm_failed}" ]; then
            selinux_provision_failed "hugmesh node-policy module(s) not in the ${type} store after the manifest load:${hm_failed} — see ${STATE_DIR}/selinux-modules.status and the semodule stderr above"
        fi
        # The modules ship with rules still tagged '# INFERRED-WIDE' in
        # specs/selinux/*.te; they are meant to run PERMISSIVE until a real
        # protected build+boot has produced an AVC pass to narrow them against.
        # An operator who set .selinux.mode=enforcing in provision.json gets them
        # enforced from this boot on — say so loudly rather than silently.
        [ "${mode}" = "enforcing" ] && \
            warn "SELinux mode=enforcing AND hugmesh node policy loaded: those modules' INFERRED-WIDE rules have not been narrowed against a real AVC pass. Prefer permissive + /etc/init.d/selinux-enforce-gate."
    fi
    # ── END hugmesh node-policy load ──
    # After the store is built and loaded, BEFORE the relabel: the mapping changes
    # file_contexts.homedirs, which the relabel then applies to /root.
    selinux_map_root_login "${type}" "${aware}"
    selinux_desktop_booleans "${type}"
    log "Relabelling filesystem (this can take a while)"
    local relabel_ok=1
    # LIVE OVERLAY ROOT: SKIP THE FULL WALK (#503, D3). On the live ISO / is a tmpfs
    # overlay over the squashfs, and the kernel has no OVERLAY_FS_METACOPY, so every
    # file restorecon relabels is COPIED UP into RAM — a multi-GB copy-up storm on a
    # 4 GiB node. The squashfs is labelled at build time (slx_label_tree, gated by
    # live_label_gate), so there is nothing to walk; the #152 probe postcondition
    # below still asks restorecon whether /bin/sh, /etc/passwd and /usr/bin are right.
    # restorecon IS THE RELABELER. setfiles used to be tried first with restorecon
    # as an `||` fallback, and that combination is what left the fleet kernel_t.
    #
    # Measured on hugmesh-x86-amd64-pki-test-20260814T112817Z, same loaded policy,
    # and a perfectly valid file_contexts (/usr/bin(/.*)? -> ...:bin_t:s0):
    #
    #   setfiles -v -F <file_contexts> /usr/bin
    #     Relabeled /usr/bin      from <no context> to kernel
    #     Relabeled /usr/bin/dcb  from <no context> to kernel        rc=0
    #   restorecon -RF /usr/bin
    #     /usr/bin    -> system_u:object_r:bin_t:s0                  rc=0
    #     /usr/bin/sh -> system_u:object_r:shell_exec_t:s0
    #
    # setfiles writes the literal string "kernel" as EVERY label. That is not a
    # valid file context, and it is exactly why every process on the node ends up
    # kernel_t and no domain transition can occur. Worse it EXITS 0, so the `||`
    # never fired and the relabeler that works was never reached.
    #
    # restorecon reads the same policy and the same file_contexts and produces
    # correct labels — including repairing paths setfiles had already corrupted.
    # So: restorecon first, always. setfiles remains only for an image with no
    # restorecon at all, and the postcondition below catches it when it lies.
    if have findmnt && [ "$(findmnt -no FSTYPE / 2>/dev/null)" = overlay ]; then
        log "Live overlay root: labels were written at build time — skipping the full relabel (copy-up storm); probing instead"
    elif have restorecon; then
        # Containers already run on a node that just joined the cluster, and their files come and
        # go during the walk. A file that vanished needs no label; any other complaint does.
        local relabel_err; relabel_err="$(mktemp)"
        if ! restorecon -RF / 2>"${relabel_err}"; then
            if [ -s "${relabel_err}" ] && ! grep -qv 'No such file or directory' "${relabel_err}"; then
                log "$(wc -l < "${relabel_err}") file(s) of running containers vanished during the relabel; that is fine"
            else
                relabel_ok=0; warn "restorecon -RF / failed:"
                grep -v 'No such file or directory' "${relabel_err}" | head -5 | while IFS= read -r l; do warn "  ${l}"; done
            fi
        fi
        rm -f "${relabel_err}"
    elif have setfiles && [ -f "/etc/selinux/${type}/contexts/files/file_contexts" ]; then
        warn "no restorecon on this image — falling back to setfiles, which has been"
        warn "  observed writing the literal context 'kernel' for every path; the"
        warn "  postcondition below is the only thing between that and a node that"
        warn "  believes it is labelled."
        setfiles -F "/etc/selinux/${type}/contexts/files/file_contexts" / 2>/dev/null || \
            { relabel_ok=0; warn "relabel incomplete"; }
    else
        relabel_ok=0; warn "no relabeler available (neither restorecon nor setfiles)"
    fi
    # /.autorelabel carries the STANDARD semantics: it REQUESTS a relabel and is
    # removed by whatever completes one. On these images provision_selinux() IS
    # the relabeler — no rc script ever consumes the flag — so a successful
    # relabel must CONSUME it. (It used to be touched unconditionally right
    # here, AFTER the relabel, which meant selinux-enforce-gate's
    # check_relabel_clean() could never pass on any provisioned node.) After a
    # FAILED relabel, raise it instead: the labels on disk cannot be trusted,
    # and the still-present flag is exactly the "a relabel is still owed"
    # signal the enforce-gate refuses on.
    # POSTCONDITION: a relabel that changed nothing is a relabel that did not run.
    # setfiles/restorecon exit 0 when they no-op, so "it returned success" is not
    # evidence that anything was labelled — and both invocations above are
    # `2>/dev/null`, so whatever they complained about is gone.
    #
    # Measured on hugmesh-x86-amd64-pki-test-20260814T112817Z: this block logged
    # "Relabelling filesystem (this can take a while)" and the "SELinux configured"
    # line that follows it in the SAME SECOND on a 15 GB rootfs, consumed
    # /.autorelabel, and left every file unlabeled_t with all 116 processes still
    # running as kernel_t. The enforce-gate's check_relabel_clean() then had
    # nothing to object to, because the flag it keys on had been removed.
    #
    # So ask the question check_relabel_clean() asks, on a few cheap probes
    # instead of a second full-tree walk: if restorecon STILL wants to change
    # these, no relabel happened, whatever the exit status said.
    if [ "${relabel_ok}" = 1 ] && have restorecon; then
        _relabel_pending=""
        for _relabel_probe in /bin/sh /etc/passwd /usr/bin; do
            [ -e "${_relabel_probe}" ] || continue
            if [ -n "$(restorecon -nv "${_relabel_probe}" 2>/dev/null)" ]; then
                _relabel_pending="${_relabel_pending} ${_relabel_probe}"
            fi
        done
        if [ -n "${_relabel_pending}" ]; then
            relabel_ok=0
            warn "relabel reported success but restorecon still wants to relabel:${_relabel_pending}"
            warn "  -> the filesystem was NOT labelled. Every domain transition depends on"
            warn "     file labels, so SELinux confinement would be inert on this node."
        fi
    fi
    if [ "${relabel_ok}" = 1 ]; then
        rm -f /.autorelabel
    else
        touch /.autorelabel
        warn "leaving /.autorelabel set — the enforce-gate refuses to flip until a relabel completes"
    fi
    # ── HARD POSTCONDITION (selinux-aware images only) ──
    # Every load path above degrades softly (`2>/dev/null || warn`) so a broken
    # SELinux userland can never brick first boot — but on an image BUILT
    # selinux-aware a soft-failed load must not provision "normally" either.
    if [ "${aware}" = 1 ] && ! selinux_policy_loaded; then
        selinux_provision_failed "no policy loaded after provisioning (selinuxfs exposes no readable policy and getenforce does not report Enforcing/Permissive)"
        return 0
    fi
    log "SELinux configured (${mode}). Switch to enforcing after verifying: setenforce 1 + SELINUX=enforcing"
}

# ── Cluster node inventory -> /etc/hosts (reach peers by IP) ──────
# So a joining node reaches the mesh (headscale/tailscale login_server) and the
# k8s control-plane (kubeadm api_server) by IP even before DNS exists: the
# hostname-based config resolves via these /etc/hosts entries.
provision_hosts() {
    jqe '.nodes' || return 0
    local n i ip name dom facade pki_ip
    n="$(jqm '.nodes | length')"
    dom="$(jqm '.hugmesh.cluster_domain // ""')"
    # Fail-closed: dom/facade/pki_ip and every node ip/name below are written VERBATIM into
    # /etc/hosts; a newline or whitespace in any of them injects arbitrary host lines (e.g.
    # mapping the control-plane name to an attacker IP = first-boot join MITM), the same class
    # the resolve_cp_dns_name() + magic_dns_domain gates fence off. Reject anything that is not a
    # bare DNS name / IP literal — blank a malformed OPTIONAL value here, skip a malformed node
    # in the loop. (These gates run BEFORE the `{ … } >> /etc/hosts` block, so warn is unredirected.)
    if [ -n "${dom}" ] && [ "${dom}" != "null" ] && [[ ! "${dom}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        warn "cluster_domain is not a bare DNS name ([A-Za-z0-9._-]) — dropping the .<domain> host suffix"
        dom=""
    fi
    # Facade alias: internal nodes/laptops must resolve the public facade name to
    # the pki node's INTERNAL ip (the pki node DNATs :443 -> pki gateway), so
    # VPN/LAN traffic — especially reaching headscale via the pki gateway — never
    # loops back out to the router/external IP. Public DNS still points the same
    # name at the external IP. Override via .hugmesh.facade_host; defaults to
    # scale.<cluster_domain>.
    facade="$(jqm '.hugmesh.facade_host // ""')"
    if [ -z "${facade}" ] || [ "${facade}" = "null" ]; then
        { [ -n "${dom}" ] && [ "${dom}" != "null" ]; } && facade="scale.${dom}" || facade=""
    fi
    if [ -n "${facade}" ] && [ "${facade}" != "null" ] && [[ ! "${facade}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        warn "facade_host is not a bare DNS name ([A-Za-z0-9._-]) — dropping the facade host entry"
        facade=""
    fi
    pki_ip=""
    for ((i = 0; i < n; i++)); do
        [ "$(jqm ".nodes[$i].role")" = "pki" ] && { pki_ip="$(jqm ".nodes[$i].ip")"; break; }
    done
    if [ -n "${pki_ip}" ] && [ "${pki_ip}" != "null" ] && [[ ! "${pki_ip}" =~ ^[0-9A-Fa-f:.]+$ ]]; then
        warn "pki node ip is not an IP literal ([0-9A-Fa-f:.]) — dropping the facade/cp host entries"
        pki_ip=""
    fi
    # Stable control-plane MagicDNS name for the first-boot window: until the
    # joining node's MagicDNS converges, resolve the CP endpoint to the pki
    # node's IP so `kubeadm join <cp_dns_name>:6443` works immediately. MagicDNS
    # then takes over (and survives a pki IP change).
    local cpname; cpname="$(resolve_cp_dns_name)"
    log "Writing /etc/hosts for ${n} cluster node(s)${facade:+ + facade ${facade}}${cpname:+ + cp ${cpname}}"
    sed -i '/# >>> hugmesh nodes/,/# <<< hugmesh nodes/d' /etc/hosts 2>/dev/null || true
    {
        echo "# >>> hugmesh nodes"
        for ((i = 0; i < n; i++)); do
            ip="$(jqm ".nodes[$i].ip")"; name="$(jqm ".nodes[$i].name")"
            [ -n "${ip}" ] && [ "${ip}" != "null" ] && [ -n "${name}" ] || continue
            # >&2: this loop runs INSIDE the `{ … } >> /etc/hosts` block, so warn must NOT
            # land on stdout (which is the hosts file). Skip a node whose ip/name is not a
            # bare IP literal / hostname — a newline would inject standalone host lines.
            if [[ ! "${ip}" =~ ^[0-9A-Fa-f:.]+$ ]] || [[ ! "${name}" =~ ^[A-Za-z0-9._-]+$ ]]; then
                warn "node[$i] ip/name malformed (IP literal + [A-Za-z0-9._-] hostname only) — skipping" >&2
                continue
            fi
            if [ -n "${dom}" ] && [ "${dom}" != "null" ]; then
                echo "${ip} ${name} ${name}.${dom}"
            else
                echo "${ip} ${name}"
            fi
        done
        # Public facade name -> pki node internal IP (internal/VPN path to the pki
        # gateway + headscale; bypasses the external IP for in-cluster nodes).
        [ -n "${facade}" ] && [ -n "${pki_ip}" ] && [ "${pki_ip}" != "null" ] && echo "${pki_ip} ${facade}"
        # Stable control-plane name -> pki IP (first-boot bridge before MagicDNS).
        [ -n "${cpname}" ] && [ -n "${pki_ip}" ] && [ "${pki_ip}" != "null" ] && echo "${pki_ip} ${cpname}"
        echo "# <<< hugmesh nodes"
    } >> /etc/hosts
}

# ── Gentoo binhost client (binary OS updates over the VPN) ────────
provision_binhost() {
    local url; url="$(jqm '.binhost.url // ""')"
    [ -n "${url}" ] && [ "${url}" != "null" ] || return 0
    # make.conf may be a file or a dir; append a drop-in either way.
    if [ -d /etc/portage/make.conf ]; then
        printf 'PORTAGE_BINHOST="%s"\nFEATURES="${FEATURES} getbinpkg"\n' "${url}" \
            > /etc/portage/make.conf/zz-binhost.conf
    elif ! grep -q 'PORTAGE_BINHOST' /etc/portage/make.conf 2>/dev/null; then
        printf '\n# hugmesh binhost (binary OS updates over the VPN)\nPORTAGE_BINHOST="%s"\nFEATURES="${FEATURES} getbinpkg"\n' \
            "${url}" >> /etc/portage/make.conf
    fi
    log "Configured Gentoo binhost: ${url}"
}

# ── Calico CNI config from KEYS (control-plane) ───────────────────
# Renders the Tigera Installation CR from provision.json .calico, so pod CIDR /
# encapsulation / NAT / block size are controlled by the USB config. Runs BEFORE
# the GitOps bootstrap: ArgoCD's own pods need the pod network, so ArgoCD cannot
# be what first installs it. bootstrap/install-cni.sh puts the operator there;
# ArgoCD (apps/01-calico.yaml) takes it over afterwards.
provision_calico() {
    [ "$(jqm '.calico.enabled // false')" = "true" ] || { log "Calico config disabled"; return 0; }
    [ -f /etc/kubernetes/admin.conf ] || { log "Calico: no kubeconfig yet (apply after kubeadm init)"; return 0; }
    have kubectl || return 0
    local cni=/var/lib/hugmesh/cluster/bootstrap/install-cni.sh rc=0
    if [ -f "${cni}" ]; then
        KUBECONFIG=/etc/kubernetes/admin.conf bash "${cni}" || rc=$?
        case "${rc}" in
            0) ;;
            3) log "Calico: the cluster already has another pod network, leaving it alone"; return 0 ;;
            *) warn "Calico operator install failed: nodes stay NotReady until 'bash ${cni}' works and provisioning is run again" ;;
        esac
    fi
    local cidr enc nat block
    cidr="$(jqm '.calico.pod_cidr // "10.244.0.0/16"')"
    enc="$(jqm '.calico.encapsulation // "VXLAN"')"
    block="$(jqm '.calico.block_size // 26')"
    [ "$(jqm '.calico.nat_outgoing // true')" = "true" ] && nat=Enabled || nat=Disabled
    log "Applying Calico Installation from KEYS (cidr=${cidr} encap=${enc} nat=${nat})"
    KUBECONFIG=/etc/kubernetes/admin.conf kubectl apply -f - <<EOF 2>/dev/null \
        || warn "Calico Installation apply failed (operator CRD not ready yet?)"
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    nodeAddressAutodetectionV4:
      kubernetes: NodeInternalIP
    ipPools:
      - name: default-ipv4-ippool
        cidr: ${cidr}
        encapsulation: ${enc}
        natOutgoing: ${nat}
        blockSize: ${block}
  # Without a request the pod network is last in line for the CPU: on a busy first boot it
  # starves, and then no service finds another. Same values as apps/01-calico.yaml.
  calicoNodeDaemonSet:
    spec:
      template:
        spec:
          containers:
            - name: calico-node
              resources: { requests: { cpu: 250m, memory: 128Mi } }
EOF
    # The operator applies all of that, so it must not starve either.
    KUBECONFIG=/etc/kubernetes/admin.conf kubectl -n tigera-operator set resources deploy/tigera-operator \
        --requests=cpu=100m,memory=64Mi >/dev/null 2>&1 || warn "could not reserve CPU for the Calico operator"
}

# Enroll the org Secure Boot signing cert into MokList so the UEFI firmware
# (via shim) trusts our signed UKI and GRUB on subsequent boots. Does nothing if:
#  - not an EFI system (no /sys/firmware/efi)
#  - mokutil not available (Pi, or an image built without sbsigntools)
#  - cert already enrolled
# Enrollment is pending-reboot (MokManager confirms at next boot); the system
# continues to boot normally (shim falls through to unsigned-boot prompts until
# the cert is confirmed, after which no further action is needed).
provision_secureboot() {
    local cert_pem="/etc/hugmesh/secureboot/sb.crt"
    local cert_der="/etc/hugmesh/secureboot/sb.cer"
    local esp_cert="/boot/efi/EFI/hugmesh/sb.cer"
    # Skip on Pi / non-EFI systems (no EFI runtime services).
    [ -d /sys/firmware/efi ] || { log "secureboot: non-EFI system — skipping cert enrollment"; return 0; }
    # Prefer DER cert from ESP (guaranteed fresh after each build); fall back to rootfs copy.
    local import_cert="${cert_der}"
    [ -f "${import_cert}" ] || import_cert="${esp_cert}"
    [ -f "${import_cert}" ] || { log "secureboot: no org cert at ${cert_der} or ${esp_cert} — skipping"; return 0; }
    command -v mokutil >/dev/null || { log "secureboot: mokutil not installed — skipping cert enrollment"; return 0; }
    # Check if our cert is already in MokList or the UEFI db.
    local fp; fp="$(openssl x509 -noout -fingerprint -sha256 -in "${cert_pem}" 2>/dev/null | cut -d= -f2 | tr -d ':')"
    if [ -n "${fp}" ] && mokutil --list-enrolled 2>/dev/null | grep -qi "${fp}"; then
        log "secureboot: org cert already enrolled in MokList — nothing to do"
        return 0
    fi
    log "secureboot: scheduling org Secure Boot cert for MokList enrollment (will prompt at next reboot)"
    # --root-pw uses the root password (set by provision_users) for confirmation,
    # avoiding an interactive passphrase prompt in the headless provisioning flow.
    if mokutil --import "${import_cert}" --root-pw 2>/dev/null; then
        log "secureboot: org cert scheduled — confirm in MokManager on next reboot to activate Secure Boot chain"
    else
        log "secureboot: WARN mokutil import failed (check /var/log/keys-provision.log); Secure Boot may not verify images until cert is enrolled manually"
    fi
}

# ── Main ───────────────────────────────────────────────────────────
main() {
    # NODE-STORAGE pool reconcile: a SEPARATE entry point, dispatched before anything
    # else. It must run on an already-provisioned node with no KEYS media, so it has
    # to be reached before the DONE-marker/find_and_mount gates below — which is
    # precisely where `--pool` used to die. See provision_storage_pool().
    if [ "${1:-}" = "--pool" ]; then
        provision_storage_pool
        return $?
    fi

    log "=== keys-provision starting ==="
    ensure_host_keys

    if [ -f "${DONE_MARKER}" ] && [ "${KEYS_FORCE:-0}" != "1" ]; then
        log "Already provisioned ($(cat "${DONE_MARKER}")). Skipping."
        # still honour a force flag dropped on the media
        if find_and_mount; then
            if [ -f "${BASE}/.provision-force" ]; then
                log "Found .provision-force on media — re-provisioning"
            else
                cleanup; return 0
            fi
        else
            return 0
        fi
    else
        find_and_mount || { log "No KEYS media; nothing else to do."; return 0; }
    fi

    MANIFEST="${BASE}/provision.json"
    [ -f "${MANIFEST}" ] || MANIFEST="/dev/null"

    # STANDALONE desktop: a self-contained personal workstation. Even WITH a KEYS
    # USB present (for Secure Boot enrollment / a LUKS keyfile), it must NOT join
    # the mesh, run k8s, or wire Casdoor/OIDC SSO desktop governance. We still honour
    # ssh host keys, users, storage/LUKS, egress-VPN, secureboot, hooks and SELinux.
    local STANDALONE_IMG=false
    [ -f /etc/hugmesh/standalone ] && { STANDALONE_IMG=true; log "STANDALONE image — skipping mesh / k8s / SSO governance provisioning"; }

    provision_ssh_host_keys
    provision_identity
    provision_hosts      # peers reachable by IP before mesh/k8s join
    provision_binhost    # binary OS updates over the VPN
    provision_users
    provision_root_breakglass   # worker sticks: the break-glass root key ships with no users.json
    provision_dial_user         # BFF SSH dial account (unprivileged, no sudo) — the staged ssh/<dial_user>.authorized_keys has no owner without it
    provision_device_password   # superadmin client variant: set device password from KEYS hash
    provision_root_services     # root restarts services without a password prompt no key-only admin can answer
    provision_network
    provision_node_network      # the stick's network/ (this node's Wi-Fi and VPN), before anything needs a link
    provision_files
    provision_certs      # KEYS/certs -> system trust store, for EVERY manifest (no `files` gate)
    provision_truststore
    provision_storage
    provision_vpn        # egress-VPN provider configs (own-domain-only, 0600; service default-off)
    provision_go_live_tokens   # #1201: KEYS/go-live/<domain>.token -> /etc/hugmesh/go-live-tokens (0600)
    if ! ${STANDALONE_IMG}; then
        provision_desktop_governance   # client desktops: Discover->BFF registry remote, SSO-claim sudo gate (default-deny, empty store)
        provision_mesh_control   # OPT-IN Tor fallback for the control plane (no-op on lan)
        provision_headscale
        provision_tailscale
        provision_device_registry   # Layer-B sshd enforcement (ADMIN nodes) — after mesh join, before k8s
        provision_domain_registry   # #4 domain-registry -> brand-repo bridge (default-off; reuses Layer-B key) — after device-registry stages the pubkey
        provision_node_report_credential   # #748: this device's own report client — after every node.env writer
        provision_node_storage      # NODE-STORAGE reconcile enable (pull twin of the registry sync; inert with no registered pool)
        provision_kubernetes
        provision_mesh_enroll
        provision_backup
        provision_update     # OPT-IN binpkg auto-update plumbing (default-off; superadmin enables via ConfigMap; absence => off)
        provision_calico     # the pod network, before anything that runs as a pod
        provision_hugmesh
        provision_vault
    fi
    provision_secureboot   # schedule org SB cert MOK enrollment (EFI systems only)
    provision_run_hooks
    provision_selinux   # last: relabel the fully-provisioned filesystem

    date -u '+%Y-%m-%dT%H:%M:%SZ' > "${DONE_MARKER}"
    log "=== keys-provision complete ==="
    cleanup
}

main "$@"
