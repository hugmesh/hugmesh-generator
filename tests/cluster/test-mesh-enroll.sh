#!/usr/bin/env bash
# test-mesh-enroll.sh: cluster workers join the mesh VPN through the cluster, without a key
# on their stick (specs/usr/sbin/hugmesh-mesh-enroll and its set-up in provision.sh).
# Offline: tailscale, headscale, kubectl and curl are stubs.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
E="${REPO}/specs/usr/sbin/hugmesh-mesh-enroll"; PROV="${REPO}/specs/etc/keys-provision/provision.sh"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', expected '$3'"; fi; }
has() { if grep -F -e "$2" "$3" >/dev/null 2>&1; then ok "$1"; else bad "$1: no '$2'"; fi; }
no()  { if grep -F -e "$2" "$3" >/dev/null 2>&1; then bad "$1: found '$2'"; else ok "$1"; fi; }
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT; export W
mkdir -p "${W}/bin"; : > "${W}/kubelet.conf"
K1="mkey:$(printf 'a%.0s' {1..64})"; K2="mkey:$(printf 'b%.0s' {1..64})"
cat > "${W}/bin/tailscale" <<'S'
#!/usr/bin/env bash
case "$1" in
    status) printf '{"BackendState":"%s","AuthURL":"%s"}\n' "${S_STATE}" "$(cat "${W}/authurl" 2>/dev/null)" ;;
    up) echo "tailscale $*" >> "${W}/calls"; echo "${S_URL:-}" > "${W}/authurl" ;;
esac
S
cat > "${W}/bin/kubectl" <<'S'
#!/usr/bin/env bash
case "$*" in *"get nodes"*) cat "${W}/nodes.json" ;; *) echo "kubectl $*" >> "${W}/calls" ;; esac
S
cat > "${W}/bin/headscale" <<'S'
#!/usr/bin/env bash
case "$*" in "nodes list"*) cat "${W}/members.json" ;; *) echo "headscale $*" >> "${W}/calls" ;; esac
S
cat > "${W}/bin/curl" <<'S'
#!/usr/bin/env bash
k=no; for a in "$@"; do [ "$a" != -k ] || k=yes; u="$a"; done
case "${S_TLS:-good}:${k}:${u}" in
    good:*:https:*|untrusted:yes:https:*|plain:*:http://*) printf 200 ;; *) printf 000; exit 7 ;;
esac
S
cat > "${W}/bin/hostname" <<'S'
#!/bin/sh
echo Acme-BE-01
S
chmod +x "${W}"/bin/*
export PATH="${W}/bin:${PATH}" MESH_ENROLL_CONF="${W}/conf" MESH_ENROLL_STATE="${W}/state" KUBELET_CONF="${W}/kubelet.conf" ADMIN_CONF="${W}/admin.conf"
printf 'MODE="request"\nLOGIN="http://10.0.0.10:8080"\nMESH_USER="fleet"\nUP_ARGS="--advertise-tags=tag:hugmesh --ssh"\n' > "${W}/conf"
run() { : > "${W}/calls"; rm -f "${W}/authurl"; bash "${E}" "$@" --once > "${W}/out" 2>&1; }

echo "== a worker asks =="
S_STATE=NeedsLogin S_URL="https://10.0.0.10:8080/register/${K1}" run request
has "logs in over HTTPS although the setting says http" "--login-server https://10.0.0.10:8080" "${W}/calls"
has "keeps the stick's options" "--advertise-tags=tag:hugmesh --ssh" "${W}/calls"
has "files its public key on its own node, with its own identity" "kubectl --kubeconfig ${W}/kubelet.conf annotate node acme-be-01 --overwrite hugmesh.net/mesh-register=${K1}" "${W}/calls"
S_TLS=untrusted S_STATE=NeedsLogin run request
no "a server with an untrusted certificate gets no login" "tailscale up" "${W}/calls"
has "and the log says which file is missing" "certs/cluster-ca.crt" "${W}/out"
S_TLS=plain S_STATE=NeedsLogin S_URL="http://10.0.0.10:8080/register/${K1}" run request
has "a plain HTTP server still works" "--login-server http://10.0.0.10:8080" "${W}/calls"
S_TLS=down S_STATE=NeedsLogin run request; no "a silent server gets no login" "tailscale up" "${W}/calls"
S_STATE=NeedsLogin S_URL='https://x/register/mkey:zz' run request; no "a malformed key is not filed" annotate "${W}/calls"
S_STATE=Stopped run request; is "a client switched off by hand is left alone" "$(cat "${W}/calls")" ""
S_STATE=Running run request; has "once in, the request is withdrawn" "annotate node acme-be-01 hugmesh.net/mesh-register-" "${W}/calls"
S_STATE=Running run request; is "only once" "$(cat "${W}/calls")" ""

echo "== the control node approves =="
node() { jq -n --arg n "$1" --arg k "$2" --arg r "$3" '{metadata:{name:$n,annotations:(if $k=="" then {} else {"hugmesh.net/mesh-register":$k} end)},status:{conditions:[{type:"Ready",status:$r}]}}'; }
nodes() { jq -s '{items:.}' > "${W}/nodes.json"; }
echo '[]' > "${W}/members.json"
{ node be "${K1}" True; node late "${K2}" False; node odd '--help' True; node quiet "" True; } | nodes; run approve
is "only the Ready node with a real key is let in, for the mesh's user" "$(cat "${W}/calls")" "headscale nodes register --user fleet --key ${K1}"
jq -n --arg k "${K1}" '[{id:2,machine_key:$k}]' > "${W}/members.json"
node be "${K2}" True | nodes; run approve
no "a second machine for the same node is refused" "nodes register" "${W}/calls"; has "and said" "second machine" "${W}/out"
echo '[]' > "${W}/members.json"; run approve; has "a reinstalled node is let in once its old entry is gone" "--key ${K2}" "${W}/calls"
echo 'error' > "${W}/members.json"; run approve; is "nothing is approved while headscale does not answer" "$(cat "${W}/calls")" ""

echo "== first boot sets it up =="
fn="$(sed -n '/^provision_mesh_enroll() {/,/^}/p' "${PROV}")"
prov() { # JSON
    printf '%s' "$1" > "${W}/m.json"; rm -f "${W}/confd"; : > "${W}/calls"
    ( BASE="${W}"; MESH_ENROLL_BIN=/bin/sh MESH_ENROLL_CONFD="${W}/confd"
      jqm() { jq -r "$1" "${W}/m.json"; }; log() { :; }; warn() { echo "$*" > "${W}/warned"; }
      rc-update() { echo "rc-update $*" >> "${W}/calls"; }; rc-service() { echo "rc-service $*" >> "${W}/calls"; }
      resolve_control_endpoint() { echo http://10.0.0.10:8080; }
      eval "${fn}"; provision_mesh_enroll )
}
WK='{"tailscale":{"enabled":true,"up_args":"--advertise-tags=tag:be"},"kubernetes":{"role":"worker","bootstrap":true}}'
prov "${WK}"
is "worker" "$(grep -v '^#' "${W}/confd" | paste -sd' ')" 'MODE="request" LOGIN="http://10.0.0.10:8080" MESH_USER="" UP_ARGS="--advertise-tags=tag:be --ssh"'
has "starts in the same boot, without waiting for itself" "rc-service --nodeps hugmesh-mesh-enroll start" "${W}/calls"
prov '{"tailscale":{"enabled":true},"headscale":{"enabled":true,"users":["fleet"]},"kubernetes":{"role":"control-plane","bootstrap":true}}'
is "control node" "$(grep -v '^#' "${W}/confd" | paste -sd' ')" 'MODE="approve" LOGIN="" MESH_USER="fleet" UP_ARGS=""'
mkdir -p "${W}/tailscale"; echo k > "${W}/tailscale/authkey"; prov "${WK}"; [ ! -e "${W}/confd" ] && ok "a stick with its own key is left alone" || bad "set up despite an auth key"; rm -rf "${W}/tailscale"
prov "$(jq -c '.kubernetes.bootstrap=false' <<<"${WK}")"; [ ! -e "${W}/confd" ] && ok "not without a cluster" || bad "set up without a cluster"
prov "$(jq -c '.tailscale.up_args="--x=\"; reboot"' <<<"${WK}")"; [ ! -e "${W}/confd" ] && ok "a setting that could break out of the file is refused" || bad "wrote an unsafe setting"

echo "== every node image carries it =="
for b in "${REPO}"/build-*-stage4.sh; do
    is "$(basename "${b}")" "$(grep -cE '^install -Dm0755 .*/(usr/sbin|etc/init.d)/hugmesh-mesh-enroll" ' "${b}")" 2
done
grep -B1 -A2 'umask 077; : >> "${LOG}"' "${PROV}" | grep 'chmod 0600 "${LOG}"' >/dev/null && ok "the first-boot log (kubeadm prints its token there) is for root only" || bad "the first-boot log is readable by everyone"

echo "== test-mesh-enroll: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
