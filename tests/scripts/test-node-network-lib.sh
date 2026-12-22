#!/usr/bin/env bash
# scripts/_node-network-lib.sh: flag validation and the bake (bake and usb delivery), no build.
set -uo pipefail
R="$(cd "$(dirname "$0")/../.." && pwd)"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
chk() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $d"; fi; }
no()  { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL (should refuse): $d"; else pass=$((pass+1)); fi; }
. "$R/scripts/_node-network-lib.sh"
reset() { NN_WIFI_SSID=""; NN_WIFI_PSK_FILE=""; NN_WIFI_OPEN=false; NN_WIFI_HIDDEN=false; NN_WIFI_COUNTRY=""; NN_WIFI_DELIVERY=bake
          NN_VPN_FILE=""; NN_VPN_DELIVERY=bake; NN_DISCOVERY_METHODS=""; NN_DISCOVERY_ADDR=""; NN_DISCOVERY_ONION=""; NN_STAGE_DIR=""; ENABLE_WIFI=false; }
printf 'passphrase-123' > "$T/psk"; printf '[Interface]\nPrivateKey=k\n' > "$T/vpn"; printf 'short' > "$T/short"
chk "nothing set is inactive" bash -c ". '$R/scripts/_node-network-lib.sh'; ! nn_active"
reset; nn_set --wifi-ssid Home; no "ssid without psk" nn_validate
reset; nn_set --wifi-ssid Home; nn_set --wifi-psk-file "$T/short"; no "short psk" nn_validate
reset; nn_set --wifi-ssid Home; nn_set --wifi-psk-file "$T/psk"; chk "ssid+psk ok" nn_validate; nn_validate; chk "wifi turns ENABLE_WIFI on" test "$ENABLE_WIFI" = true
reset; nn_set --wifi-ssid Cafe; nn_set --wifi-open; chk "open ok" nn_validate
reset; nn_set --wifi-hidden; no "wifi option without ssid" nn_validate
reset; nn_set --wifi-ssid Home; nn_set --wifi-psk-file "$T/psk"; nn_set --wifi-delivery usb; no "usb needs stage dir" nn_validate
nn_set --network-stage-dir "$T/stage"; chk "usb with stage dir" nn_validate
reset; nn_set --wifi-delivery email; no "bad delivery" nn_validate
reset; nn_set --vpn-conf-file "$T/psk"; no "non-vpn file" nn_validate
reset; nn_set --vpn-conf-file "$T/vpn"; chk "vpn ok" nn_validate
reset; nn_set --discovery-methods mdns,dns; no "bad method" nn_validate
reset; nn_set --discovery-onion not-an-onion.com; no "bad onion" nn_validate
reset; nn_set --discovery-addr 'a;b'; no "bad addr" nn_validate
chk "arity: boolean" test "$(nn_flag_arity --wifi-open)" = 0
chk "arity: value" test "$(nn_flag_arity --wifi-ssid)" = 1
chk "arity: foreign flag" test -z "$(nn_flag_arity --enable-wifi)"
chk "avahi only when mdns is in play" bash -c ". '$R/scripts/_node-network-lib.sh'; NN_DISCOVERY_METHODS=addr,onion; NN_DISCOVERY_ADDR=1.2.3.4; [ -z \"\$(nn_packages)\" ]"
reset; nn_set --discovery-addr 1.2.3.4; chk "explicit discovery needs avahi" test "$(nn_packages)" = net-dns/avahi
reset; nn_set --wifi-ssid Home; chk "wifi alone (standalone) needs no avahi" test -z "$(nn_packages)"

# bake: baked wifi + vpn into the sysroot, secrets 600, control name from SUPERDOMAIN, services linked
reset; nn_set --wifi-ssid Home; nn_set --wifi-psk-file "$T/psk"; nn_set --vpn-conf-file "$T/vpn"; nn_set --wifi-hidden
S="$T/sys"; SUPERDOMAIN=mesh.example.org nn_bake "$S" "$R/specs" backend 2>/dev/null
chk "wifi.conf baked" grep -q '^SSID=Home$' "$S/etc/hugmesh/network/wifi.conf"
chk "psk baked 600" test "$(stat -c %a "$S/etc/hugmesh/network/wifi.psk")" = 600
chk "psk content" test "$(cat "$S/etc/hugmesh/network/wifi.psk")" = passphrase-123
chk "vpn baked 600" test "$(stat -c %a "$S/etc/hugmesh/network/vpn.conf")" = 600
chk "control name derived" grep -q '^CONTROL_NAME=hs.mesh-control.example.org$' "$S/etc/hugmesh/discovery.conf"
reset; nn_set --wifi-ssid Home; nn_set --wifi-open; S5="$T/sys5"; nn_bake "$S5" "$R/specs" desktop 2>/dev/null; chk "no control name = no discovery services" test ! -e "$S5/etc/runlevels/default/hugmesh-pki-discover"
reset; nn_set --wifi-ssid Home; nn_set --wifi-psk-file "$T/psk"; nn_set --vpn-conf-file "$T/vpn"; nn_set --wifi-hidden; S="$T/sys"; SUPERDOMAIN=mesh.example.org nn_bake "$S" "$R/specs" backend 2>/dev/null
chk "non-pki gets discover" test -L "$S/etc/runlevels/default/hugmesh-pki-discover"
chk "non-pki has no announce" test ! -e "$S/etc/runlevels/default/hugmesh-pki-announce"
chk "net-provision linked" test -L "$S/etc/runlevels/default/hugmesh-net-provision"
chk "scripts installed" test -x "$S/usr/sbin/hugmesh-pki-discover"
S2="$T/sys2"; SUPERDOMAIN=mesh.example.org nn_bake "$S2" "$R/specs" pki 2>/dev/null
chk "pki gets announce" test -L "$S2/etc/runlevels/default/hugmesh-pki-announce"
# usb: nothing secret in the sysroot
reset; nn_set --wifi-ssid Home; nn_set --wifi-psk-file "$T/psk"; nn_set --wifi-delivery usb; nn_set --network-stage-dir "$T/stage"
S3="$T/sys3"; nn_bake "$S3" "$R/specs" backend 2>/dev/null
chk "usb: psk staged 600" test "$(stat -c %a "$T/stage/wifi.psk")" = 600
chk "usb: no psk in image" test ! -e "$S3/etc/hugmesh/network/wifi.psk"
chk "usb: wifi.conf staged" grep -q '^PSK_FILE=wifi.psk$' "$T/stage/wifi.conf"

# the builders run under set -euo pipefail: every bake must survive it (an open network has no wifi.psk)
strict() { bash -c 'set -euo pipefail; . "$1/scripts/_node-network-lib.sh"; r="$1"; s="$2"; shift 2; ENABLE_WIFI=auto
    while [ $# -gt 0 ]; do case "$(nn_flag_arity "$1")" in 0) nn_set "$1"; shift ;; *) nn_set "$1" "$2"; shift 2 ;; esac; done
    nn_validate; nn_packages >/dev/null; nn_bake "$s" "$r/specs" "${R_ROLE:-backend}"; echo REACHED' _ "$R" "$@" 2>/dev/null | grep -x REACHED >/dev/null; }
chk "set -e: open network bakes" strict "$T/e1" --wifi-ssid Cafe --wifi-open
chk "open network: conf baked, no psk" bash -c "grep -q '^SECURITY=open$' '$T/e1/etc/hugmesh/network/wifi.conf' && [ ! -e '$T/e1/etc/hugmesh/network/wifi.psk' ]"
chk "set -e: no option bakes" strict "$T/e2"
chk "set -e: vpn only bakes" strict "$T/e3" --vpn-conf-file "$T/vpn"

# a reused sysroot (--resume) never keeps a secret that is no longer asked for
N="etc/hugmesh/network"; RL="etc/runlevels/default"
strict "$T/r" --wifi-ssid Home --wifi-psk-file "$T/psk" --vpn-conf-file "$T/vpn"; chk "resume: first bake has both" test -f "$T/r/$N/wifi.psk" -a -f "$T/r/$N/vpn.conf" -a -L "$T/r/$RL/hugmesh-egress-vpn"
strict "$T/r" --wifi-ssid Home --wifi-psk-file "$T/psk" --wifi-delivery usb --network-stage-dir "$T/stage2"
chk "resume with usb: no secret left in the image" bash -c "[ ! -e '$T/r/$N/wifi.psk' ] && [ ! -e '$T/r/$N/wifi.conf' ] && [ ! -e '$T/r/$N/vpn.conf' ]"
chk "resume without a vpn: service unlinked" test ! -L "$T/r/$RL/hugmesh-egress-vpn"
strict "$T/r" --wifi-ssid Home --wifi-psk-file "$T/psk"; strict "$T/r"
chk "resume with no option: nothing left" bash -c "[ ! -e '$T/r/$N' ] && [ ! -e '$T/r/etc/hugmesh/discovery.conf' ] && [ ! -L '$T/r/$RL/hugmesh-net-provision' ]"

# the VPN is started, per image class, with the userland it needs
chk "node vpn: egress service linked" bash -c "[ -L '$T/e3/$RL/hugmesh-egress-vpn' ] && [ \"\$(cat '$T/e3/etc/hugmesh/node-vpn')\" = node ]"
R_ROLE=desktop strict "$T/e4" --vpn-conf-file "$T/vpn"
chk "desktop vpn: NetworkManager hook, no node service" bash -c "[ -x '$T/e4/etc/local.d/06-node-vpn.start' ] && [ -x '$T/e4/usr/sbin/hugmesh-egress-vpn' ] && [ ! -L '$T/e4/$RL/hugmesh-egress-vpn' ] && sh -n '$T/e4/etc/local.d/06-node-vpn.start'"
reset; nn_set --vpn-conf-file "$T/vpn"; chk "wireguard userland" test "$(ROLE=backend nn_packages)" = net-vpn/wireguard-tools
printf 'client\nremote vpn.example.org 1194\n' > "$T/ovpn"
reset; nn_set --vpn-conf-file "$T/ovpn"; chk "openvpn userland on a node" test "$(ROLE=backend nn_packages)" = net-vpn/openvpn
chk "openvpn on a desktop adds the NM plugin" bash -c "[ \"\$1\" = 'net-vpn/openvpn net-vpn/networkmanager-openvpn ' ]" _ "$(ROLE=desktop nn_packages | tr '\n' ' ')"
ROLE=desktop; no "openvpn on an ARM desktop" nn_validate; NN_NM_OPENVPN=true; chk "openvpn on an x86 desktop" nn_validate; NN_NM_OPENVPN=false; unset ROLE
reset; nn_set --vpn-conf-file "$T/vpn"; EGRESS_VPN_FILE=x; no "two VPNs on one image" nn_validate; unset EGRESS_VPN_FILE

# discovery: the ports, the onion's Tor, avahi only with mdns
chk "LAN port is headscale's own" grep -q '^LAN_PORT=8080$' "$S/etc/hugmesh/discovery.conf"
chk "headscale really listens there" grep -q '^listen_addr: 0.0.0.0:8080$' "$R/specs/etc/headscale/config.yaml"
reset; nn_set --discovery-onion abc.onion; no "onion on the lan transport (no Tor)" nn_validate
MESH_CONTROL_TRANSPORT=lan+onion; chk "onion with a Tor transport" nn_validate; unset MESH_CONTROL_TRANSPORT
reset; nn_set --discovery-methods addr; nn_set --discovery-addr 10.0.0.5; S6="$T/sys6"; SUPERDOMAIN=mesh.example.org nn_bake "$S6" "$R/specs" backend 2>/dev/null
chk "no mdns = avahi not linked" test ! -L "$S6/$RL/avahi-daemon"

# unset = byte no-op
reset; S4="$T/sys4"; nn_bake "$S4" "$R/specs" backend 2>/dev/null; chk "no options bakes nothing" test ! -e "$S4/etc/hugmesh"
echo "node-network-lib: ${pass} passed, ${fail} failed"; [ "${fail}" -eq 0 ]
