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
    NONINTERACTIVE=1 BRAND=acme CLUSTER_DOMAIN=example.org ORG=AcmeOrg bash "${REPO}/scripts/gen-provision-keys.sh" --random -r "${r}" -o "${W}/${r}" >"${W}/${r}.log" 2>&1 & pids+=($!)
done
for p in "${pids[@]}"; do wait "${p}" || { echo "  FAIL gen-provision-keys.sh failed"; tail -5 "${W}"/*.log; exit 1; }; done
cp -a "${W}" "${W}.fresh"; trap 'rm -rf "${W}.fresh"; [ -n "${KEEP_DIR:-}" ] || rm -rf "${W}"' EXIT
link() { bash "${LINK}" --pki "${W}/pki=192.168.77.10" --worker "${W}/backend=192.168.77.11" --worker "${W}/frontend=192.168.77.12" "$@" 2>&1; }
pj() { jq -r "$2" "${W}/$1/provision.json"; }
KC="${W}/pki/kubernetes/kubeadm-config.yaml"
tok() { sed -n 's/^  - token: "\(.*\)"$/\1/p' "${KC}"; }

echo "== linking =="
if out="$(link --node desk-pc=192.168.77.50)"; then ok "links three generated trees"; else bad "refused: ${out}"; fi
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

echo "== the mesh VPN =="
for r in backend frontend; do
    is "${r}: trusts the control plane's VPN server" "$(openssl x509 -noout -fingerprint -sha256 -in "${W}/${r}/certs/cluster-ca.crt" 2>&1)" "$(openssl x509 -noout -fingerprint -sha256 -in "${W}/pki/certs/cluster-ca.crt")"
    is "${r}: the certificate only" "$(grep -c PRIVATE "${W}/${r}/certs/cluster-ca.crt")" 0
    is "${r}: offers no routes" "$(pj "${r}" '.tailscale.up_args' | grep -c -e --advertise-routes)" 0
    is "${r}: keeps its tags" "$(pj "${r}" '.tailscale.up_args' | grep -c -e --advertise-tags=tag:hugmesh)" 1
done
is "the control plane offers the cluster to machines outside it" "$(pj pki '.tailscale.up_args' | grep -c -e '--advertise-routes=10.244.0.0/16,10.96.0.0/12')" 1
is "no node takes the cluster's own ranges from the VPN" "$(for r in pki backend frontend; do pj "${r}" '.tailscale.up_args'; done | grep -c -e --accept-routes)" 0
is "answers can come back from pods on other nodes" "$(pj pki '.tailscale.up_args' | grep -c -e --snat-subnet-routes=false)" 0

echo "== linking again =="
link --token-ttl 48 >/dev/null || bad "second run refused"
T2="$(tok)"
[ -n "${T2}" ] && [ "${T2}" != "${T}" ] && ok "a new token replaces the old one" || bad "token not replaced"
is "worker follows" "$(pj backend '.kubernetes.join.token')" "${T2}"
is "one token only" "$(grep -c '^  - token:' "${KC}")" 1
is "one address in the certificate list" "$(grep -c '^    - 192.168.77.10 ' "${KC}")" 1
is "lifetime" "$(grep -c '^    ttl: "48h0m0s"$' "${KC}")" 1
is "CA kept" "$(pj backend .kubernetes.join.ca_cert_hash)" "${H}"

echo "== the kubelet registers the cluster's address =="
is "backend: kubelet setting" "$(sed -n 's/^KUBELET_EXTRA_ARGS=//p' "${W}/backend/kubernetes/kubelet.confd")" '"--node-ip=192.168.77.11"'
is "backend: installed once, other files kept" "$(jq -c '[.files[].dest]' "${W}/backend/provision.json")" '["/usr/local/share/ca-certificates/hugmesh-cluster-ca.crt","/etc/conf.d/kubelet"]'
is "fixed LAN addresses: no network profile" "$(find "${W}"/{pki,backend,frontend} -name '*.nmconnection' | wc -l)" 0
# keys-provision's own label step must keep the setting, and the kubelet must see both.
fn="$(awk '/^_stage_kubelet_node_labels\(\)/{f=1} f{print} f&&/^}/{exit}' "${REPO}/specs/etc/keys-provision/provision.sh")"
tag="$(grep -m1 '^_KUBELET_LABELS_TAG=' "${REPO}/specs/etc/keys-provision/provision.sh")"
cp "${W}/backend/kubernetes/kubelet.confd" "${W}/confd"
( log(){ :; }; warn(){ :; }; eval "${tag}"; eval "${fn}"; MANIFEST="${W}/backend/provision.json" KUBELET_CONFD="${W}/confd" _stage_kubelet_node_labels )
is "address and labels both reach the kubelet" "$(. "${W}/confd"; echo "${KUBELET_EXTRA_ARGS}")" "--node-ip=192.168.77.11 --node-labels=hugmesh.net/backend=true"

echo "== no addresses given: the router's may change =="
if o="$(bash "${LINK}" --pki "${W}/pki" --worker "${W}/backend" --worker "${W}/frontend" 2>&1)"; then ok "links without any address"; else bad "refused: ${o}"; fi
i=10
for r in pki backend frontend; do
    c="${W}/${r}/network/hugmesh-cluster-lan.nmconnection"
    is "${r}: asks the router AND keeps 10.213.77.${i}" "$(grep -A3 '^\[ipv4\]' "${c}" | grep -E '^(method|address1)' | paste -sd' ')" "method=auto address1=10.213.77.${i}/24"
    is "${r}: kubelet uses the private one" "$(grep -c -- "--node-ip=10.213.77.${i} --resolv-conf=/etc/hugmesh/pod-resolv.conf\"" "${W}/${r}/kubernetes/kubelet.confd")" 1
    is "${r}: pods get name servers that are not the router's" "$(paste -sd' ' "${W}/${r}/$(pj "${r}" '.files[]|select(.dest=="/etc/hugmesh/pod-resolv.conf").src')")" "nameserver 1.1.1.1 nameserver 9.9.9.9"
    is "${r}: everyone's private address" "$(pj "${r}" '[.nodes[].ip]|join(" ")')" "10.213.77.10 10.213.77.11 10.213.77.12"
    i=$((i+1))
done
is "workers join the private address" "$(pj frontend .kubernetes.join.api_server)" 10.213.77.10:6443
is "the old address is gone from the certificate list" "$(grep -c '192.168.77' "${KC}")" 0

bash "${LINK}" --pki "${W}/pki" --worker "${W}/backend" --worker "${W}/frontend" --dns 10.9.9.1 >/dev/null 2>&1
is "other name servers can be chosen" "$(cat "${W}/backend/kubernetes/pod-resolv.conf")" "nameserver 10.9.9.1"
is "and the file is listed once" "$(pj backend '[.files[]|select(.dest=="/etc/hugmesh/pod-resolv.conf")]|length')" 1
link >/dev/null || bad "linking with fixed addresses again refused"
is "fixed LAN addresses: the pods' name servers are left alone" "$(find "${W}"/{pki,backend,frontend} -name pod-resolv.conf | wc -l) $(grep -c resolv-conf "${W}/backend/kubernetes/kubelet.confd") $(pj backend '[.files[]|select(.dest=="/etc/hugmesh/pod-resolv.conf")]|length')" "0 0 0"

echo "== the frontend machine shares the backend's load =="
labels() { pj "$1" '.hugmesh.node_labels // {} | to_entries | map("\(.key | sub("hugmesh.net/"; ""))=\(.value)") | sort | join(" ")'; }
grep 'also runs backend services' <<<"$(link)" >/dev/null && ok "says so" || bad "does not say so"
is "frontend: takes backend services, marked as sharing" "$(labels frontend)" "backend-overflow=true backend=true frontend=true"
is "backend: unmarked, it stays the public edge" "$(labels backend)" "backend=true"
grep 'also runs backend services' <<<"$(link --dedicated)" >/dev/null && bad "--dedicated still says it shares" || ok "--dedicated says nothing"
is "--dedicated undoes it" "$(labels frontend)" "frontend=true"
link >/dev/null || bad "linking again refused"
for f in cluster/apps/10-ingress-nginx.yaml cluster/manifests/lan-dns/deployment.yaml cluster/manifests/coturn-public/deployment-hostnetwork.yaml; do
    is "${f##*/}: stays off a sharing node" "$(python3 - "${REPO}/specs/${f}" <<'PY'
import sys, yaml
d = next(yaml.safe_load_all(open(sys.argv[1])))
s = d["spec"]
s = yaml.safe_load(s["source"]["helm"]["values"])["controller"] if d["kind"] == "Application" else s["template"]["spec"]
t = s["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
print(t == [{"matchExpressions": [{"key": "hugmesh.net/backend-overflow", "operator": "NotIn", "values": ["true"]}]}])
PY
)" True
done
is "bootstrap: the LAN's ingress address is the real backend's" "$(grep -c "^BACKEND_IP=.*backend=true,hugmesh.net/backend-overflow!=true'" "${REPO}/specs/cluster/bootstrap/bootstrap.sh")" 1

echo "== a worker waits for the control plane =="
pf() { awk -v n="$1" '$0 ~ "^"n"\\(\\)"{f=1} f{print} f&&/^}/{exit}' "${REPO}/specs/etc/keys-provision/provision.sh"; }
join() { # ANSWERS-AFTER-N-TRIES MAX-WAIT -> what happened, in order
    ( N=0; log(){ echo "log $*"; }; warn(){ echo "warn $*"; }; have(){ :; }
      tries="$1"; curl(){ N=$((N+1)); [ "${N}" -gt "${tries}" ]; }
      kubeadm(){ echo "kubeadm after ${N} tries"; }
      eval "$(pf _wait_for_control_plane)"; eval "$(pf _kubeadm_join)"
      KUBEADM_JOIN_WAIT="$2" KUBEADM_JOIN_WAIT_STEP=0.1 _kubeadm_join 10.213.77.10:6443 t h ) 2>&1; }
o="$(join 3 30)"
is "joins once the API answers" "$(grep kubeadm\ after <<<"${o}")" "kubeadm after 4 tries"
is "says that it is waiting, once a minute at most" "$(grep -c 'log Waiting for the control plane' <<<"${o}")" 1
o="$(join 999 1)"
is "gives up waiting, says so, and still tries" "$(grep -cE 'warn the control plane .* did not answer within 1s|^kubeadm after' <<<"${o}")" 2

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
refuse "an address for some trees only" "for every tree or for none" "${A[@]}" --worker "${W}/backend"
refuse "an address inside the service range" "not a private LAN" --pki "${W}/pki=10.96.0.10" "${B[@]}"
refuse "a private net inside the pod range" "--private-net" --pki "${W}/pki" --worker "${W}/backend" --private-net 10.244.3.0/24
refuse "a name server that is not an address" "--dns" --pki "${W}/pki" --worker "${W}/backend" --dns $'1.1.1.1\nsearch evil'
refuse "name servers with fixed addresses" "only for trees" "${A[@]}" "${B[@]}" --dns 1.1.1.1
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=x -addext "subjectAltName=IP:192.0.2.1" -keyout /dev/null -out "${W}/pki/headscale/tls.crt" 2>/dev/null
refuse "a headscale certificate for another address" "does not cover" --pki "${W}/pki" --worker "${W}/backend"
rm -f "${W}/pki/headscale/tls.crt"
refuse "no worker" "at least one --worker" "${A[@]}"
refuse "token lifetime out of range" "--token-ttl" "${A[@]}" "${B[@]}" --token-ttl 169
mkdir -p "${W}/backend/kubernetes/pki"; echo x > "${W}/backend/kubernetes/pki/ca.key"
refuse "worker carrying a CA key" "must not" "${A[@]}" "${B[@]}"
rm -f "${W}/backend/kubernetes/pki/ca.key"
cp "${W}/pki/kubernetes/pki/ca.key" "${W}/ca.key.bak"; openssl genrsa -out "${W}/pki/kubernetes/pki/ca.key" 2048 2>/dev/null
refuse "CA key of another CA" "does not belong" "${A[@]}" "${B[@]}"
mv "${W}/ca.key.bak" "${W}/pki/kubernetes/pki/ca.key"

echo "== the brand reaches everything first boot installs =="
HC="${W}.fresh/pki/headscale/config.yaml"
is "host names" "$(for r in pki backend frontend; do jq -r .hostname "${W}.fresh/${r}/provision.json"; done | paste -sd' ')" "acme-pki acme-be-01 acme-fe-01"
is "Vault address and base path" "$(jq -r '.vault.address + " " + .vault.base_path' "${W}.fresh/pki/provision.json")" "https://vault.example.org acme"
is "backup namespaces" "$(jq -r '[.backup.postgres[].namespace|select(startswith("hugmesh-"))]|length' "${W}.fresh/pki/provision.json")" 0
is "API certificate names" "$(grep -cE '^    - acme-pki(\.acme\.internal)?$' "${W}.fresh/pki/kubernetes/kubeadm-config.yaml")" 2
is "headscale address" "$(sed -n 's/^server_url: //p' "${HC}")" https://scale.example.org
is "sign-in issuer" "$(sed -n 's/^  issuer: //p' "${HC}")" '"http://casdoor.acme-pki.svc.cluster.local:8000"'
is "sign-in group" "$(grep -A1 '^  allowed_groups:' "${HC}" | tail -1 | tr -d ' ')" -AcmeOrg/headscale
is "no default site name left in a setting" "$(for r in pki backend frontend; do sed 's/#.*//' "${W}.fresh/${r}/headscale/config.yaml" "${W}.fresh/${r}/kubernetes/kubeadm-config.yaml"; jq -r 'with_entries(select(.key|startswith("_comment")|not)) | .. | strings' "${W}.fresh/${r}/provision.json"; done | grep -c 'hugmesh\.net$')" 0
is "frozen tag kept" "$(jq -r '.tailscale.up_args' "${W}.fresh/pki/provision.json" | grep -c 'tag:hugmesh,tag:pki')" 1
if NONINTERACTIVE=1 BRAND=acme CLUSTER_DOMAIN=$'a.example\nb' bash "${REPO}/scripts/gen-provision-keys.sh" --random -r backend -o "${W}/evil" >/dev/null 2>&1; then bad "a domain with a newline was accepted"; else ok "a domain with a newline is refused"; fi

echo "== an unlinked tree is still not ready (what this script is for) =="
is "generator leaves bootstrap off" "$(jq -r .kubernetes.bootstrap "${W}.fresh/backend/provision.json")" false

echo "== test-link-mesh-keys: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
