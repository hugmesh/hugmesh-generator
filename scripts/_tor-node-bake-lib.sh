#!/usr/bin/env bash
# _tor-node-bake-lib.sh — SOURCED helper: bake the Tor v3 onion NODE service's agents
# into an image sysroot (hugmesh-generator#579).
#
# WHO CALLS IT. The jetson and the two Orange Pi node builders (build-jetson-stage4.sh,
# build-orangepi5-stage4.sh, build-orangepi4-lts-stage4.sh), on cluster NODE roles. Until
# #579 those three builders baked no Tor at all: the Orange Pi node path refused the
# `tor` slug, and the Jetson builder accepted it and baked the cluster half only (the
# tor NetworkPolicy Application, with no daemon behind it). The x86 and Raspberry Pi
# builders keep their own proven inline copies of these lines; this file holds the SAME
# file list (tests/scripts/test-tor-node-contract.sh section F pins the two equal, so
# neither can drift).
#
# WHAT IT BAKES. The reconcile agent (managed /etc/tor/torrc + the off-git v3 keypair),
# its ingress half (#614), its signed-export half (#629, which sources the baked
# registry-verify.sh), the person-facing hugmesh-tor-rotate (#1642), their OpenRC oneshot, and the cron drop-in STAGED at
# /etc/hugmesh/registry/cron-tor-reconcile. INERT by itself: nothing is linked into a
# runlevel and nothing is placed in /etc/cron.d here. The builder's own
# `if _tor_node_selected; then … fi` runlevel block links TOR_NODE_SERVICES and places
# the cron (tor_node_place_cron) only when tor is selected on a node role, and its
# package resolver adds TOR_NODE_PACKAGES (net-vpn/tor) only then. Unselected, the image
# carries no net-vpn/tor, no link and no cron, which is what assert_tor_node_contract
# (tests/qemu/assertions.sh) grades as "tor not selected".
#
# NO `set -e` here: the caller owns its shell options.

# The files, as "<spec path relative to SHARED_SPECS> <sysroot path> <mode>".
TOR_NODE_BAKE_FILES="usr/sbin/hugmesh-tor-reconcile /usr/sbin/hugmesh-tor-reconcile 0755
usr/sbin/hugmesh-tor-ingress-admit /usr/sbin/hugmesh-tor-ingress-admit 0755
usr/sbin/hugmesh-tor-export-sync /usr/sbin/hugmesh-tor-export-sync 0755
usr/sbin/hugmesh-tor-rotate /usr/sbin/hugmesh-tor-rotate 0755
usr/lib/hugmesh/tor-verify.sh /usr/lib/hugmesh/tor-verify.sh 0644
etc/init.d/hugmesh-tor-reconcile /etc/init.d/hugmesh-tor-reconcile 0755
etc/cron.d/hugmesh-tor-reconcile /etc/hugmesh/registry/cron-tor-reconcile 0644"

# bake_tor_node_agent <SYSROOT> <SHARED_SPECS>
# Install every TOR_NODE_BAKE_FILES entry. rc=1 (naming the path) on a missing spec.
bake_tor_node_agent() {
    local _s="${1:?bake_tor_node_agent: SYSROOT}"
    local _sh="${2:?bake_tor_node_agent: SHARED_SPECS}"
    local _src
    local _dst
    local _mode
    while read -r _src _dst _mode; do
        [ -n "${_src}" ] || continue
        if [ ! -f "${_sh}/${_src}" ]; then
            printf 'ERROR: tor node bake: missing spec %s\n' "${_sh}/${_src}" >&2
            return 1
        fi
        mkdir -p "${_s}$(dirname "${_dst}")"
        cp "${_sh}/${_src}" "${_s}${_dst}" || return 1
        chmod "${_mode}" "${_s}${_dst}" || return 1
    done <<< "${TOR_NODE_BAKE_FILES}"
    return 0
}

# tor_node_place_cron <SYSROOT> — place the staged cron drop-in into /etc/cron.d
# (called from the builder's tor runlevel block, so only when tor is selected).
tor_node_place_cron() {
    local _s="${1:?tor_node_place_cron: SYSROOT}"
    [ -f "${_s}/etc/hugmesh/registry/cron-tor-reconcile" ] || return 0
    mkdir -p "${_s}/etc/cron.d"
    cp -f "${_s}/etc/hugmesh/registry/cron-tor-reconcile" "${_s}/etc/cron.d/hugmesh-tor-reconcile"
}
