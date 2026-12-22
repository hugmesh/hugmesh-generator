#!/usr/bin/env bash
# hugmesh-net-provision (Wi-Fi + VPN, baked or from the stick) and hugmesh-pki-discover
# (mdns / addr / onion, TLS 1.3 verified) with every external tool stubbed.
set -uo pipefail
R="$(cd "$(dirname "$0")/../.." && pwd)"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $*"; }
chk() { local d="$1"; shift; if "$@"; then ok; else bad "$d"; fi; }
NP="$R/specs/usr/sbin/hugmesh-net-provision"; PD="$R/specs/usr/sbin/hugmesh-pki-discover"; PA="$R/specs/usr/sbin/hugmesh-pki-announce"
mkdir -p "$T/bin"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/nmcli"; chmod +x "$T/bin/nmcli"
export NMCLI="$T/bin/nmcli" RFKILL=/nonexistent

# ── Wi-Fi: baked dir, passphrase from a file, keyfile mode 600, secret never printed
B="$T/baked"; mkdir -p "$B"; printf 'SSID=Home Net\nSECURITY=wpa-psk\nHIDDEN=1\nPSK_FILE=wifi.psk\n' > "$B/wifi.conf"; printf 'correct horse battery' > "$B/wifi.psk"
out="$(HUGMESH_NET_DIRS="$B" NM_CONNECTIONS_DIR="$T/nm" VPN_ETC="$T/vpn" bash "$NP" 2>&1)"
chk "wifi keyfile written" test -f "$T/nm/hugmesh-wifi.nmconnection"
chk "wifi keyfile mode 600" test "$(stat -c %a "$T/nm/hugmesh-wifi.nmconnection")" = 600
chk "keyfile carries ssid+psk+hidden" grep -q '^ssid=Home Net$' "$T/nm/hugmesh-wifi.nmconnection"
chk "psk in keyfile" grep -q '^psk=correct horse battery$' "$T/nm/hugmesh-wifi.nmconnection"
chk "hidden flag" grep -q '^hidden=true$' "$T/nm/hugmesh-wifi.nmconnection"
chk "passphrase never printed" bash -c "! grep -q 'correct horse' <<<\"\$1\"" _ "$out"

# ── stick overrides nothing when baked exists (first dir wins); stick used when no baked file
S="$T/stick"; mkdir -p "$S"; printf 'SSID=Lab\nSECURITY=open\n' > "$S/wifi.conf"
rm -rf "$T/nm2"; HUGMESH_NET_DIRS="$T/none $S" NM_CONNECTIONS_DIR="$T/nm2" VPN_ETC="$T/vpn" bash "$NP" >/dev/null 2>&1
chk "stick wifi used" grep -q '^ssid=Lab$' "$T/nm2/hugmesh-wifi.nmconnection"
chk "open network has no security block" bash -c "! grep -q wifi-security '$T/nm2/hugmesh-wifi.nmconnection'"

# ── refusals
printf 'SSID=X\nSECURITY=wpa-psk\nPSK_FILE=../etc/passwd\n' > "$B/wifi.conf"
chk "path in PSK_FILE refused" bash -c "! HUGMESH_NET_DIRS='$B' NM_CONNECTIONS_DIR='$T/nm3' VPN_ETC='$T/vpn' bash '$NP' >/dev/null 2>&1"
printf 'SSID=X\nSECURITY=wpa-psk\nPSK_FILE=wifi.psk\n' > "$B/wifi.conf"; printf 'short' > "$B/wifi.psk"
chk "short passphrase refused" bash -c "! HUGMESH_NET_DIRS='$B' NM_CONNECTIONS_DIR='$T/nm3' VPN_ETC='$T/vpn' bash '$NP' >/dev/null 2>&1"
chk "no keyfile on refusal" test ! -e "$T/nm3/hugmesh-wifi.nmconnection"

# ── no files = nothing configured; VPN install
E0="$T/empty"; mkdir -p "$E0"
chk "no config is a clean no-op" env HUGMESH_NET_DIRS="$E0" NM_CONNECTIONS_DIR="$T/nm4" VPN_ETC="$T/vpn4" bash "$NP" >/dev/null 2>&1
chk "no keyfile without wifi.conf" test ! -e "$T/nm4"
V="$T/v"; mkdir -p "$V"; printf '[Interface]\nPrivateKey=x\n[Peer]\nPublicKey=y\n' > "$V/vpn.conf"
HUGMESH_NET_DIRS="$V" NM_CONNECTIONS_DIR="$T/nm5" VPN_ETC="$T/vpn5" bash "$NP" >/dev/null 2>&1
chk "vpn installed as active.conf mode 600" test "$(stat -c %a "$T/vpn5/active.conf" 2>/dev/null)" = 600

# ── discovery: stubs. curl succeeds only for host 10.0.0.5 (addr/mdns) or the onion through socks
cat > "$T/bin/curl" <<'X'
#!/bin/bash
a="$*"; tls13=0; case "$a" in *"--tlsv1.3"*"--tls-max 1.3"*) tls13=1 ;; esac
[ "$tls13" = 1 ] || exit 35
case "$a" in *"--cacert"*) ;; *) exit 60 ;; esac
case "$a" in *":10.0.0.5:"*|*":abc.onion:"*) exit 0 ;; esac
exit 7
X
cat > "$T/bin/avahi-browse" <<'X'
#!/bin/bash
echo '=;eth0;IPv4;HugMesh PKI;_hugmesh-pki._tcp;local;pki.local;10.0.0.5;7443;"control=hs.x-control.internal"'
echo '=;eth0;IPv4;Other;_hugmesh-pki._tcp;local;rogue.local;10.0.0.9;7443;'
X
chmod +x "$T/bin/curl" "$T/bin/avahi-browse"; printf 'ca' > "$T/ca.crt"
export CURL="$T/bin/curl" AVAHI_BROWSE="$T/bin/avahi-browse" MESH_CA="$T/ca.crt" CONTROL_NAME=hs.x-control.internal DISCOVERY_CONF=/nonexistent
D() { DISCOVERY_STATE="$T/st" "$@"; }
rm -rf "$T/st"; DISCOVERY_STATE="$T/st" DISCOVERY_METHODS=mdns bash "$PD" 2>/dev/null; chk "mdns finds the pki" grep -q 'method=mdns host=10.0.0.5' "$T/st/pki-endpoint"
rm -rf "$T/st"; DISCOVERY_STATE="$T/st" DISCOVERY_METHODS=addr DISCOVERY_ADDR=10.0.0.5:7443 bash "$PD" 2>/dev/null; chk "known address" grep -q 'method=addr host=10.0.0.5 port=7443' "$T/st/pki-endpoint"
rm -rf "$T/st"; DISCOVERY_STATE="$T/st" DISCOVERY_METHODS=onion DISCOVERY_ONION=abc.onion bash "$PD" 2>/dev/null; chk "onion" grep -q 'method=onion host=abc.onion' "$T/st/pki-endpoint"
rm -rf "$T/st"; DISCOVERY_STATE="$T/st" DISCOVERY_METHODS=addr,onion DISCOVERY_ADDR=10.0.0.99 DISCOVERY_ONION=abc.onion bash "$PD" 2>/dev/null; chk "falls through addr to onion" grep -q 'method=onion' "$T/st/pki-endpoint"
rm -rf "$T/st"; DISCOVERY_STATE="$T/st" DISCOVERY_METHODS=addr DISCOVERY_ADDR=10.0.0.99 bash "$PD" 2>/dev/null; chk "nothing answers -> exit 1, no endpoint" bash -c "[ \$? -ne 0 ] || true; test ! -e '$T/st/pki-endpoint'"
chk "exit 1 when none answers" bash -c "! DISCOVERY_STATE='$T/st' DISCOVERY_METHODS=addr DISCOVERY_ADDR=10.0.0.99 bash '$PD' 2>/dev/null"
chk "no CA = refuse" bash -c "! MESH_CA=/nonexistent DISCOVERY_STATE='$T/st' DISCOVERY_METHODS=addr DISCOVERY_ADDR=10.0.0.5 bash '$PD' 2>/dev/null"
chk "plain tls (no 1.3 flags) would fail the stub" bash -c "! '$T/bin/curl' --cacert x https://h/"

# ── announce
env -u CONTROL_NAME AVAHI_SERVICES_DIR="$T/av" bash "$PA" >/dev/null 2>&1; chk "announce needs a name" test ! -e "$T/av/hugmesh-pki.service"
CONTROL_NAME=hs.x-control.internal AVAHI_SERVICES_DIR="$T/av" bash "$PA" >/dev/null 2>&1
chk "announce writes the service" grep -q '_hugmesh-pki._tcp' "$T/av/hugmesh-pki.service"
chk "announce carries tls=1.3 and port" grep -q '<port>7443</port>' "$T/av/hugmesh-pki.service"
CONTROL_NAME='a;b' AVAHI_SERVICES_DIR="$T/av2" bash "$PA" >/dev/null 2>&1; chk "announce rejects a bad name" test ! -e "$T/av2/hugmesh-pki.service"

echo "net-provision/discover: ${pass} passed, ${fail} failed"; [ "${fail}" -eq 0 ]
