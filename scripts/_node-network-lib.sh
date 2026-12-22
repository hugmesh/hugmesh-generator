#!/usr/bin/env bash
# _node-network-lib.sh — per-node network options shared by the x86 and rpi5 builders:
# Wi-Fi, a per-node VPN, and how the node finds its PKI (mdns, a known address, the control onion).
# Runtime halves: specs/usr/sbin/hugmesh-net-provision, hugmesh-pki-discover, hugmesh-pki-announce.
# Studio half: studio/hugmesh_studio/core/node_network.py (same words, same files).
#
#   --wifi-ssid NAME  --wifi-psk-file FILE | --wifi-open  [--wifi-hidden] [--wifi-country CC]
#   --wifi-delivery bake|usb    bake: into /etc/hugmesh/network of the image
#                               usb : written to --network-stage-dir for the KEYS stick (network/)
#   --vpn-conf-file FILE        WireGuard/OpenVPN config for THIS image only (no flag = no VPN)
#   --vpn-delivery bake|usb
#   --discovery-methods LIST    mdns,addr,onion in the order tried (default mdns,addr,onion)
#   --discovery-addr HOST[:PORT]  --discovery-onion NAME.onion
#   --network-stage-dir DIR     where usb-delivered files go
# A secret is read from a file and written mode 600; it is never taken on the command line.

NN_WIFI_SSID=""; NN_WIFI_PSK_FILE=""; NN_WIFI_OPEN=false; NN_WIFI_HIDDEN=false; NN_WIFI_COUNTRY=""
NN_WIFI_DELIVERY="bake"; NN_VPN_FILE=""; NN_VPN_DELIVERY="bake"
NN_DISCOVERY_METHODS=""; NN_DISCOVERY_ADDR=""; NN_DISCOVERY_ONION=""; NN_STAGE_DIR=""
# true only where the builder can merge NetworkManager's OpenVPN plugin (x86).
NN_NM_OPENVPN="${NN_NM_OPENVPN:-false}"

# nn_client ROLE: a person's device (its VPN is a NetworkManager connection that carries all
# its internet traffic) as opposed to a cluster node (the split-tunnel hugmesh-egress-vpn service).
nn_client() { ${ROLE_CLIENT:-false} || [ "$1" = desktop ]; }
nn_vpn_kind() { if grep -qE '^\[Interface\]' "${NN_VPN_FILE}"; then echo wireguard; else echo openvpn; fi; }

# nn_flag_arity FLAG -> 0 (boolean) / 1 (takes a value) / "" (not ours)
nn_flag_arity() {
    case "$1" in
        --wifi-open|--wifi-hidden) echo 0 ;;
        --wifi-ssid|--wifi-psk-file|--wifi-country|--wifi-delivery|--vpn-conf-file|--vpn-delivery|\
        --discovery-methods|--discovery-addr|--discovery-onion|--network-stage-dir) echo 1 ;;
    esac
}
nn_set() {   # nn_set FLAG [VALUE]
    case "$1" in
        --wifi-ssid) NN_WIFI_SSID="$2" ;;           --wifi-psk-file) NN_WIFI_PSK_FILE="$2" ;;
        --wifi-open) NN_WIFI_OPEN=true ;;           --wifi-hidden) NN_WIFI_HIDDEN=true ;;
        --wifi-country) NN_WIFI_COUNTRY="$2" ;;     --wifi-delivery) NN_WIFI_DELIVERY="$2" ;;
        --vpn-conf-file) NN_VPN_FILE="$2" ;;        --vpn-delivery) NN_VPN_DELIVERY="$2" ;;
        --discovery-methods) NN_DISCOVERY_METHODS="$2" ;;
        --discovery-addr) NN_DISCOVERY_ADDR="$2" ;; --discovery-onion) NN_DISCOVERY_ONION="$2" ;;
        --network-stage-dir) NN_STAGE_DIR="$2" ;;
    esac
}
nn_active() {   # any node-network option given?
    [ -n "${NN_WIFI_SSID}${NN_VPN_FILE}${NN_DISCOVERY_METHODS}${NN_DISCOVERY_ADDR}${NN_DISCOVERY_ONION}" ]
}
# nn_validate: rc 0 ok; prints why on stderr otherwise. Sets ENABLE_WIFI=true when a Wi-Fi is given.
nn_validate() {
    local m
    case "${NN_WIFI_DELIVERY}" in bake|usb) ;; *) echo "--wifi-delivery must be bake or usb" >&2; return 1 ;; esac
    case "${NN_VPN_DELIVERY}" in bake|usb) ;; *) echo "--vpn-delivery must be bake or usb" >&2; return 1 ;; esac
    if [ -n "${NN_WIFI_SSID}" ]; then
        case "${NN_WIFI_SSID}" in *[[:cntrl:]]*) echo "--wifi-ssid has a control character" >&2; return 1 ;; esac
        if ! ${NN_WIFI_OPEN}; then
            [ -n "${NN_WIFI_PSK_FILE}" ] || { echo "--wifi-ssid needs --wifi-psk-file FILE (or --wifi-open)" >&2; return 1; }
            [ -r "${NN_WIFI_PSK_FILE}" ] || { echo "--wifi-psk-file ${NN_WIFI_PSK_FILE} is not readable" >&2; return 1; }
            local n; n="$(tr -d '\r\n' < "${NN_WIFI_PSK_FILE}" | wc -c)"
            { [ "${n}" -ge 8 ] && [ "${n}" -le 63 ]; } || { echo "the Wi-Fi passphrase must be 8-63 characters" >&2; return 1; }
        fi
        ENABLE_WIFI=true
    elif [ -n "${NN_WIFI_PSK_FILE}" ] || ${NN_WIFI_OPEN} || ${NN_WIFI_HIDDEN} || [ -n "${NN_WIFI_COUNTRY}" ]; then
        echo "Wi-Fi options need --wifi-ssid" >&2; return 1
    fi
    if [ -n "${NN_VPN_FILE}" ]; then
        [ -r "${NN_VPN_FILE}" ] || { echo "--vpn-conf-file ${NN_VPN_FILE} is not readable" >&2; return 1; }
        grep -qE '^\[Interface\]|^client|^remote ' "${NN_VPN_FILE}" || { echo "--vpn-conf-file is not a WireGuard or OpenVPN config" >&2; return 1; }
        if [ -n "${EGRESS_VPN_FILE:-}" ]; then echo "--vpn-conf-file and --egress-vpn both name this image's VPN: give one" >&2; return 1; fi
        if [ "$(nn_vpn_kind)" = openvpn ] && nn_client "${ROLE:-}" && ! ${NN_NM_OPENVPN}; then
            echo "--vpn-conf-file: an OpenVPN config on a desktop image works on x86 only; use a WireGuard config" >&2; return 1
        fi
    fi
    for m in ${NN_DISCOVERY_METHODS//,/ }; do
        case "${m}" in mdns|addr|onion) ;; *) echo "--discovery-methods: unknown '${m}' (mdns, addr, onion)" >&2; return 1 ;; esac
    done
    case "${NN_DISCOVERY_ADDR}" in *[!A-Za-z0-9.:\[\]-]*) echo "--discovery-addr must be a host or IP[:port]" >&2; return 1 ;; esac
    case "${NN_DISCOVERY_ONION}" in ""|*.onion) ;; *) echo "--discovery-onion must end in .onion" >&2; return 1 ;; esac
    # The onion is dialled through the node's own Tor, which only a Tor control transport bakes.
    if [ -n "${NN_DISCOVERY_ONION}" ] && [ "${MESH_CONTROL_TRANSPORT:-lan}" = lan ]; then
        echo "--discovery-onion needs Tor on the node: add --mesh-control-transport lan+onion (or onion)" >&2; return 1
    fi
    if [ -z "${NN_STAGE_DIR}" ]; then
        if [ -n "${NN_WIFI_SSID}" ] && [ "${NN_WIFI_DELIVERY}" = usb ]; then echo "usb delivery needs --network-stage-dir DIR" >&2; return 1; fi
        if [ -n "${NN_VPN_FILE}" ] && [ "${NN_VPN_DELIVERY}" = usb ]; then echo "usb delivery needs --network-stage-dir DIR" >&2; return 1; fi
    fi
    return 0
}
# nn_packages: portage atoms the options need (the VPN's userland, mdns announce/browse), one per line.
nn_packages() {
    nn_active || return 0
    if [ -n "${NN_VPN_FILE}" ]; then
        case "$(nn_vpn_kind)" in
            wireguard) echo "net-vpn/wireguard-tools" ;;
            openvpn)   echo "net-vpn/openvpn"; if nn_client "${ROLE:-}"; then echo "net-vpn/networkmanager-openvpn"; fi ;;
        esac
    fi
    # mDNS only matters where there is a PKI to find: a mesh image (SUPERDOMAIN) or an explicit request.
    [ -n "${NN_DISCOVERY_METHODS}${NN_DISCOVERY_ADDR}${NN_DISCOVERY_ONION}${SUPERDOMAIN:-}" ] || return 0
    case ",${NN_DISCOVERY_METHODS:-mdns,addr,onion}," in *,mdns,*) echo "net-dns/avahi" ;; esac
    return 0
}

# nn_clear SYSROOT: drop what an EARLIER bake left in a reused sysroot (--resume), so a secret that
# is no longer asked for never ships. Only what nn_bake itself writes; discovery.conf marks its bake.
nn_clear() {
    local sysroot="$1" s
    [ -e "${sysroot}/etc/hugmesh/network" ] || [ -e "${sysroot}/etc/hugmesh/discovery.conf" ] || return 0
    rm -rf "${sysroot}/etc/hugmesh/network"
    rm -f "${sysroot}/etc/hugmesh/discovery.conf" "${sysroot}/etc/hugmesh/node-vpn" "${sysroot}/etc/local.d/06-node-vpn.start"
    for s in hugmesh-net-provision hugmesh-pki-discover hugmesh-pki-announce hugmesh-egress-vpn avahi-daemon; do
        rm -f "${sysroot}/etc/runlevels/default/${s}"
    done
}

# nn_bake SYSROOT SHARED_SPECS ROLE [CONTROL_NAME]
nn_bake() {
    local sysroot="$1" specs="$2" role="$3" cname="${4:-}" d="" bake="${1}/etc/hugmesh/network"
    nn_clear "${sysroot}" || return 1
    nn_active || return 0
    # The control name every node dials (docs/MESH-CONTROL-OVER-TOR.md): hs.<first label>-control.<rest>.
    if [ -z "${cname}" ] && [ -n "${SUPERDOMAIN:-}" ] && [ "${SUPERDOMAIN#*.}" != "${SUPERDOMAIN}" ]; then
        cname="hs.${SUPERDOMAIN%%.*}-control.${SUPERDOMAIN#*.}"
    fi
    mkdir -p "${sysroot}/usr/sbin" "${sysroot}/etc/init.d" "${sysroot}/etc/hugmesh"
    local s
    for s in hugmesh-net-provision hugmesh-pki-discover hugmesh-pki-announce; do
        cp "${specs}/usr/sbin/${s}" "${sysroot}/usr/sbin/${s}"; chmod 755 "${sysroot}/usr/sbin/${s}"
    done
    for s in hugmesh-net-provision hugmesh-pki-discover hugmesh-pki-announce; do
        cp "${specs}/etc/init.d/${s}" "${sysroot}/etc/init.d/${s}"; chmod 755 "${sysroot}/etc/init.d/${s}"
    done
    ( umask 077
      mkdir -p "${bake}"; chmod 700 "${bake}"
      if [ -n "${NN_WIFI_SSID}" ]; then
          local w="${bake}"; [ "${NN_WIFI_DELIVERY}" = usb ] && { w="${NN_STAGE_DIR}"; mkdir -p "${w}"; }
          { printf 'SSID=%s\nSECURITY=%s\nHIDDEN=%s\n' "${NN_WIFI_SSID}" "$(${NN_WIFI_OPEN} && echo open || echo wpa-psk)" "$(${NN_WIFI_HIDDEN} && echo 1 || echo 0)"
            [ -n "${NN_WIFI_COUNTRY}" ] && printf 'COUNTRY=%s\n'  "${NN_WIFI_COUNTRY}"
            ${NN_WIFI_OPEN} || printf 'PSK_FILE=wifi.psk\n'; } > "${w}/wifi.conf"
          chmod 600 "${w}/wifi.conf"
          if ${NN_WIFI_OPEN}; then rm -f "${w}/wifi.psk"
          else tr -d '\r\n' < "${NN_WIFI_PSK_FILE}" > "${w}/wifi.psk"; chmod 600 "${w}/wifi.psk"; fi
      fi
      if [ -n "${NN_VPN_FILE}" ]; then
          local v="${bake}"; [ "${NN_VPN_DELIVERY}" = usb ] && { v="${NN_STAGE_DIR}"; mkdir -p "${v}"; }
          cp "${NN_VPN_FILE}" "${v}/vpn.conf"; chmod 600 "${v}/vpn.conf"
      fi
      { echo "DISCOVERY_METHODS=${NN_DISCOVERY_METHODS:-mdns,addr,onion}"
        [ -n "${NN_DISCOVERY_ADDR}" ]  && echo "DISCOVERY_ADDR=${NN_DISCOVERY_ADDR}"
        [ -n "${NN_DISCOVERY_ONION}" ] && echo "DISCOVERY_ONION=${NN_DISCOVERY_ONION}"
        [ -n "${cname}" ] && echo "CONTROL_NAME=${cname}"
        # Two ports (docs/MESH-CONTROL-OVER-TOR.md): headscale itself on the LAN, the control onion's virtual port.
        echo "LAN_PORT=8080"
        echo "CONTROL_PORT=7443"; } > "${sysroot}/etc/hugmesh/discovery.conf"
      chmod 644 "${sysroot}/etc/hugmesh/discovery.conf" )
    local rl="${sysroot}/etc/runlevels/default"; mkdir -p "${rl}"
    ln -sf /etc/init.d/hugmesh-net-provision "${rl}/hugmesh-net-provision"
    if [ -n "${NN_VPN_FILE}" ]; then
        if nn_client "${role}"; then
            # NetworkManager is up by the time `local` runs, not when net-provision does.
            mkdir -p "${sysroot}/etc/local.d"
            echo desktop > "${sysroot}/etc/hugmesh/node-vpn"
            cp "${specs}/usr/sbin/hugmesh-egress-vpn" "${sysroot}/usr/sbin/hugmesh-egress-vpn"
            printf '%s\n' '#!/bin/sh' '# --vpn-conf-file: this image'"'"'s own VPN, brought up at every boot (scripts/_node-network-lib.sh).' \
                '[ -d /etc/hugmesh/egress ] || exit 0' \
                '/usr/sbin/hugmesh-egress-vpn up || echo "[node-vpn] the VPN did not come up" >&2' \
                'exit 0' > "${sysroot}/etc/local.d/06-node-vpn.start"
            chmod 755 "${sysroot}/usr/sbin/hugmesh-egress-vpn" "${sysroot}/etc/local.d/06-node-vpn.start"
        else
            echo node > "${sysroot}/etc/hugmesh/node-vpn"
            ln -sf /etc/init.d/hugmesh-egress-vpn "${rl}/hugmesh-egress-vpn"
        fi
    fi
    # Discovery services run only where there is a PKI to find (a control name is known).
    if [ -n "${cname}" ]; then
        if [ "${role}" = pki ]; then ln -sf /etc/init.d/hugmesh-pki-announce "${rl}/hugmesh-pki-announce"
        else ln -sf /etc/init.d/hugmesh-pki-discover "${rl}/hugmesh-pki-discover"; fi
        case ",${NN_DISCOVERY_METHODS:-mdns,addr,onion}," in
            *,mdns,*) ln -sf /etc/init.d/avahi-daemon "${rl}/avahi-daemon" ;; esac
    fi
    echo "baked node network: wifi=$([ -n "${NN_WIFI_SSID}" ] && echo "yes(${NN_WIFI_DELIVERY})" || echo no) vpn=$([ -n "${NN_VPN_FILE}" ] && echo "yes(${NN_VPN_DELIVERY})" || echo no) discovery=${NN_DISCOVERY_METHODS:-mdns,addr,onion}" >&2
}
