#!/usr/bin/env bash
# test-link-mesh-keys.sh: three trees from the real gen-provision-keys.sh, linked by
# scripts/link-mesh-keys.sh, must hold everything first boot needs to form one cluster.
# Offline; prints no key or token. Set KEEP_DIR to keep the linked trees for inspection.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LINK="${REPO}/scripts/link-mesh-keys.sh"
for t in jq openssl python3 ssh-keygen; do command -v "${t}" >/dev/null || { echo "FAIL: missing ${t}"; exit 1; }; done
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', expected '$3'"; fi; }
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT
W="${KEEP_DIR:-${W}}"; mkdir -p "${W}"

pids=()
for r in pki backend frontend; do
    NONINTERACTIVE=1 bash "${REPO}/scripts/gen-provision-keys.sh" --random -r "${r}" -o "${W}/${r}" >"${W}/${r}.log" 2>&1 & pids+=($!)
done
for p in "${pids[@]}"; do wait "${p}" || { echo "  FAIL gen-provision-keys.sh failed"; tail -5 "${W}"/*.log; exit 1; }; done
cp -a "${W}" "${W}.fresh"; trap 'rm -rf "${W}.fresh"; [ -n "${KEEP_DIR:-}" ] || rm -rf "${W}"' EXIT
link() { bash "${LINK}" --pki "${W}/pki=192.168.77.10" --worker "${W}/backend=192.168.77.11" --worker "${W}/frontend=192.168.77.12" "$@" 2>&1; }
pj() { jq -r "$2" "${W}/$1/provision.json"; }
KC="${W}/pki/kubernetes/kubeadm-config.yaml"
tok() { sed -n 's/^  - token: "\(.*\)"$/\1/p' "${KC}"; }

echo "== linking =="
if out="$(link --domain example.org --node desk-pc=192.168.77.50)"; then ok "links three generated trees"; else bad "refused: ${out}"; fi
T="$(tok)"
[[ "${T}" =~ ^[a-z0-9]{6}\.[a-z0-9]{16}$ ]] && ok "the control plane's config pins a well-formed token" || bad "no well-formed token in the kubeadm config"
H="sha256:$(openssl x509 -pubkey -noout -in "${W}/pki/kubernetes/pki/ca.crt" | openssl pkey -pubin -outform der | openssl dgst -sha256 | awk '{print $NF}')"
for r in backend frontend; do
    [ "$(pj "${r}" .kubernetes.join.token)" = "${T}" ] && ok "${r}: same token as the control plane" || bad "${r}: a different token"
    is "${r}: hash of the control plane's CA" "$(pj "${r}" .kubernetes.join.ca_cert_hash)" "${H}"
    is "${r}: joins the control plane's address" "$(pj "${r}" .kubernetes.join.api_server)" 192.168.77.10:6443
    [ ! -e "${W}/${r}/kubernetes/pki/ca.key" ] && ok "${r}: no CA private key" || bad "${r}: holds the CA private key"
done
for r in pki backend frontend; do
    is "${r}: bootstraps by itself" "$(pj "${r}" .kubernetes.bootstrap)" true
    is "${r}: knows every machine, no template address left" "$(pj "${r}" '[.nodes[].ip]|join(" ")')" "192.168.77.10 192.168.77.11 192.168.77.12 192.168.77.50"
    is "${r}: site domain" "$(pj "${r}" .hugmesh.cluster_domain)" example.org
    is "${r}: manifest mode" "$(stat -c %a "${W}/${r}/provision.json")" 600
done
is "pki: facade name follows the domain" "$(pj pki .hugmesh.facade_host)" scale.example.org
is "kubeadm config mode" "$(stat -c %a "${KC}")" 600
is "CA key mode" "$(stat -c %a "${W}/pki/kubernetes/pki/ca.key")" 600
is "advertises the LAN address" "$(grep -c '^  advertiseAddress: 192.168.77.10$' "${KC}")" 1
is "API certificate covers the LAN address" "$(grep -c '^    - 192.168.77.10 ' "${KC}")" 1
is "Secret encryption is still configured" "$(grep -c 'name: encryption-provider-config' "${KC}")" 1
if grep -F -e "${T}" -e "${H}" <<<"${out}" >/dev/null; then bad "output shows the token or the hash"; else ok "output shows neither token nor hash"; fi

echo "== linking again =="
link --domain example.org --token-ttl 48 >/dev/null || bad "second run refused"
T2="$(tok)"
[ -n "${T2}" ] && [ "${T2}" != "${T}" ] && ok "a new token replaces the old one" || bad "token not replaced"
is "worker follows" "$(pj backend '.kubernetes.join.token')" "${T2}"
is "one token only" "$(grep -c '^  - token:' "${KC}")" 1
is "one address in the certificate list" "$(grep -c '^    - 192.168.77.10 ' "${KC}")" 1
is "lifetime" "$(grep -c '^    ttl: "48h0m0s"$' "${KC}")" 1
is "CA kept" "$(pj backend .kubernetes.join.ca_cert_hash)" "${H}"

echo "== refusals change nothing =="
sum() { (cd "${W}" && find pki backend frontend -type f -exec sha256sum {} + | sort | sha256sum); }
refuse() { # NAME EXPECTED-TEXT ARGS...
    local n="$1" want="$2" before o; shift 2; before="$(sum)"
    if o="$(bash "${LINK}" "$@" 2>&1)"; then bad "${n}: accepted"; return; fi
    if grep -F -e "${want}" <<<"${o}" >/dev/null && [ "$(sum)" = "${before}" ]; then ok "${n}"; else bad "${n}: ${o}"; fi
}
A=(--pki "${W}/pki=192.168.77.10"); B=(--worker "${W}/backend=192.168.77.11")
refuse "public address" "not a private LAN" --pki "${W}/pki=8.8.8.8" "${B[@]}"
refuse "same address twice" "used twice" "${A[@]}" --worker "${W}/backend=192.168.77.10"
refuse "roles swapped" "expected 'control-plane'" --pki "${W}/backend=192.168.77.10" --worker "${W}/pki=192.168.77.11"
refuse "no worker" "at least one --worker" "${A[@]}"
refuse "token lifetime out of range" "--token-ttl" "${A[@]}" "${B[@]}" --token-ttl 169
refuse "domain with a newline" "not a DNS name" "${A[@]}" "${B[@]}" --domain $'a.example\nb'
mkdir -p "${W}/backend/kubernetes/pki"; echo x > "${W}/backend/kubernetes/pki/ca.key"
refuse "worker carrying a CA key" "must not" "${A[@]}" "${B[@]}"
rm -f "${W}/backend/kubernetes/pki/ca.key"
cp "${W}/pki/kubernetes/pki/ca.key" "${W}/ca.key.bak"; openssl genrsa -out "${W}/pki/kubernetes/pki/ca.key" 2048 2>/dev/null
refuse "CA key of another CA" "does not belong" "${A[@]}" "${B[@]}"
mv "${W}/ca.key.bak" "${W}/pki/kubernetes/pki/ca.key"

echo "== an unlinked tree is still not ready (what this script is for) =="
is "generator leaves bootstrap off" "$(jq -r .kubernetes.bootstrap "${W}.fresh/backend/provision.json")" false

echo "== test-link-mesh-keys: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
