#!/usr/bin/env bash
# link-mesh-keys.sh: turn separately generated KEYS trees into the sticks of ONE cluster.
#
# gen-provision-keys.sh makes one tree per node, and leaves what only the whole set can
# know as placeholders: the workers' join token and CA hash, the other nodes' addresses,
# and kubernetes.bootstrap=false. This fills them in BEFORE any node boots, so nothing
# has to be copied off a running control plane:
#   * one Kubernetes CA on the pki tree (kept if it is there, else created) and its hash
#     on the workers. A worker tree never receives a CA private key;
#   * one bootstrap token, valid for --token-ttl after `kubeadm init`;
#   * the nodes' real LAN addresses and names, on every tree;
#   * the mesh CA certificate on every worker (the certificate, never its key): the
#     control plane's VPN server is only trusted through it;
#   * VPN options that leave the cluster's network alone. The nodes share a LAN and reach
#     each other's pods over it. A node that also takes the pod and service ranges from the
#     VPN loses its OWN pods and every service, so only the control plane offers them, for
#     machines outside the cluster, and no node accepts them;
#   * frontend workers may also run backend services. The backend's reserve about 10 GB
#     together, more than one 8 GB machine has, and pods that do not fit never start. The
#     public ingress, LAN DNS, public TURN and go-live stay on the real backend node.
# Running it again on the same trees replaces the token and keeps the CA.
#
#   scripts/link-mesh-keys.sh --pki DIR --worker DIR [--worker DIR ...]
#
# Without addresses the router needs no setup: every node keeps the address the router
# hands out (it may change at any time) for everything outside, and ALSO gets a private,
# unchanging one on the same cable, which the cluster uses. The control plane's address is
# in its certificates and in etcd, so that one can never be a changing address. All nodes
# must share one network (one router or switch). With DIR=IP the addresses are the LAN's
# own, and keeping them fixed (static or reserved) is up to you.
#
# It does not mint a mesh (headscale) auth key: only a running headscale can. Nodes join
# the cluster over the LAN, and the cluster then lets them into the VPN
# (hugmesh-mesh-enroll). It prints no secret.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
Usage: link-mesh-keys.sh --pki DIR[=IP] --worker DIR[=IP] [options]
  --pki DIR[=IP]     The control plane's KEYS tree
  --worker DIR[=IP]  A worker's KEYS tree (repeatable)
                     Give =IP for every tree (fixed LAN addresses) or for none (the
                     router's addresses may change; the nodes get private ones)
  --private-net NET  The private /24 used when no address is given
                     (default 10.213.77.0/24; change it if your LAN uses that range)
  --dns IP[,IP]      Name servers the cluster's pods use when no address is given (default
                     1.1.1.1,9.9.9.9): they would keep the router's old one otherwise
  --node NAME=IP     Another machine every node should know by name (repeatable)
  --dedicated        Keep backend services off the frontend workers (default: they share
                     the load; do this only if the backend machine has 16 GB or more)
  --unique-names     Number worker trees that have the same host name (be-01, be-02)
                     instead of refusing them
  --token-ttl HOURS  How long after `kubeadm init` workers can join: 1-168 (default 24)
USAGE
}

PKI="" TTL=24 PNET="" DNS="" SHARE=true SHARED=false RENAME=false; WORKERS=() EXTRA=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dedicated) SHARE=false; shift; continue ;;
        --unique-names) RENAME=true; shift; continue ;;
        --pki|--worker|--node|--private-net|--dns|--token-ttl) [ $# -ge 2 ] || die "$1 needs a value" ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
    case "$1" in
        --pki) [ -z "${PKI}" ] || die "--pki given twice"; PKI="$2" ;;
        --worker) WORKERS+=("$2") ;;
        --node) EXTRA+=("$2") ;;
        --private-net) PNET="$2" ;;
        --dns) DNS="$2" ;;
        --token-ttl) TTL="$2" ;;
    esac
    shift 2
done
[ -n "${PKI}" ] || die "--pki DIR is required"
[ "${#WORKERS[@]}" -gt 0 ] || die "at least one --worker DIR is required"
[[ "${TTL}" =~ ^[1-9][0-9]{0,2}$ ]] && [ "${TTL}" -le 168 ] || die "--token-ttl must be 1-168 hours"
for t in jq openssl python3; do command -v "${t}" >/dev/null || die "missing ${t}"; done

is_lan_ip() {
    python3 - "$1" <<'PY'
import ipaddress, sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
except ValueError:
    sys.exit(1)
def within(*nets):
    return any(ip in ipaddress.ip_network(n) for n in nets)
# 10.244/16 and 10.96/12 are the cluster's own pod and service addresses.
sys.exit(not within("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
         or within("10.244.0.0/16", "10.96.0.0/12"))
PY
}

# ── No addresses given: hand out private ones ────────────────────────────────
PRIVATE=false given=0
for t in "${PKI}" "${WORKERS[@]}"; do [[ "${t}" != *=* ]] || given=$((given + 1)); done
if [ "${given}" -eq 0 ]; then
    PRIVATE=true PNET="${PNET:-10.213.77.0/24}"
    [[ "${PNET}" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\.0/24$ ]] && is_lan_ip "${BASH_REMATCH[1]}.10" \
        || die "--private-net '${PNET}' must be a private /24 such as 10.213.77.0/24, outside 10.96.0.0/12 and 10.244.0.0/16"
    [[ "${PNET}" =~ ^(.*)\.0/24$ ]]; base="${BASH_REMATCH[1]}"
    [ "${#WORKERS[@]}" -le 200 ] || die "too many workers for one /24"
    PKI+="=${base}.10"
    for i in "${!WORKERS[@]}"; do WORKERS[i]+="=${base}.$((11 + i))"; done
elif [ "${given}" -ne $((${#WORKERS[@]} + 1)) ]; then
    die "give an address (DIR=IP) for every tree or for none"
elif [ -n "${PNET}${DNS}" ]; then
    die "--private-net and --dns are only for trees given without an address"
fi
[[ "${DNS}" =~ ^[0-9A-Fa-f:.,]*$ ]] || die "--dns takes IP addresses separated by commas"
IFS=, read -r -a RESOLVERS <<<"${DNS:-1.1.1.1,9.9.9.9}"
[ "${#RESOLVERS[@]}" -ge 1 ] && [ "${#RESOLVERS[@]}" -le 3 ] || die "--dns takes one to three addresses"
python3 -c 'import ipaddress, sys
for a in sys.argv[1:]: ipaddress.ip_address(a)' "${RESOLVERS[@]}" 2>/dev/null || die "--dns '${DNS}' is not a list of IP addresses"

# ── Check everything before changing anything ────────────────────────────────
umask 077
NODES='[]' SEEN_IP=" " SEEN_NAME=" "
add_node() { # NAME IP ROLE
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "'$1' is not a host name"
    is_lan_ip "$2" || die "'$2' (for $1) is not a private LAN IPv4 address outside the cluster's own 10.96.0.0/12 and 10.244.0.0/16"
    case "${SEEN_IP}" in *" $2 "*) die "address $2 is used twice" ;; esac
    case "${SEEN_NAME}" in *" $1 "*) die "host name $1 is used twice: set a different .hostname in one tree" ;; esac
    SEEN_IP+="$2 " SEEN_NAME+="$1 "
    NODES="$(jq -c --arg n "$1" --arg i "$2" --arg r "$3" '. + [{name:$n, ip:$i, role:$r}]' <<<"${NODES}")"
}
# Trees made one at a time all carry their role's first name.
unique_name() { # DIR
    local pj="$1/provision.json" name base n
    name="$(jq -r '.hostname // ""' "${pj}" 2>/dev/null)" || return 0
    case "${SEEN_NAME}" in *" ${name} "*) ;; *) return 0 ;; esac
    if [[ "${name}" =~ ^(.*-)([0-9]+)$ ]]; then base="${BASH_REMATCH[1]}" n=$((10#${BASH_REMATCH[2]})); else base="${name}-" n=1; fi
    while case "${SEEN_NAME}" in *" ${name} "*) true ;; *) false ;; esac; do n=$((n + 1)); printf -v name '%s%02d' "${base}" "${n}"; done
    jq --arg n "${name}" '.hostname = $n' "${pj}" > "${pj}.tmp" && mv -f "${pj}.tmp" "${pj}"
}
add_tree() { # DIR=IP control-plane|worker
    local dir="${1%=*}" ip="${1##*=}" pj role
    pj="${dir}/provision.json"
    jq -e . "${pj}" >/dev/null 2>&1 || die "${pj} is missing or not JSON (make the tree with gen-provision-keys.sh)"
    role="$(jq -r '.kubernetes.role // ""' "${pj}")"
    [ "${role}" = "$2" ] || die "${dir}: .kubernetes.role is '${role}', expected '$2'"
    add_node "$(jq -r '.hostname // ""' "${pj}")" "${ip}" "$(jq -r '.hugmesh.role // "worker"' "${pj}")"
}
add_tree "${PKI}" control-plane
PKI_DIR="${PKI%=*}" PKI_IP="${PKI##*=}"
for w in "${WORKERS[@]}"; do
    ! ${RENAME} || unique_name "${w%=*}"
    add_tree "${w}" worker
    [ ! -e "${w%=*}/kubernetes/pki/ca.key" ] || die "${w%=*} carries a Kubernetes CA private key; a worker must not"
done
for e in "${EXTRA[@]}"; do
    [[ "${e}" == *=* ]] || die "--node '${e}' must be NAME=IP"
    add_node "${e%=*}" "${e##*=}" host
done
# A ready-made headscale certificate (external CA) must name the address the nodes dial.
if [ -f "${PKI_DIR}/headscale/tls.crt" ] \
   && ! openssl x509 -noout -checkip "${PKI_IP}" -in "${PKI_DIR}/headscale/tls.crt" | grep 'does match' >/dev/null; then
    die "${PKI_DIR}/headscale/tls.crt does not cover ${PKI_IP}: make that tree again with --pki-ip ${PKI_IP}"
fi
MESH_CA="${PKI_DIR}/certs/cluster-ca.crt"
[ ! -f "${MESH_CA}" ] || openssl x509 -noout -in "${MESH_CA}" 2>/dev/null || die "${MESH_CA} is not a certificate"
KCFG="${PKI_DIR}/kubernetes/kubeadm-config.yaml"
[ -f "${KCFG}" ] || die "${KCFG} is missing"
CA="${PKI_DIR}/kubernetes/pki/ca"
if [ -e "${CA}.crt" ] || [ -e "${CA}.key" ]; then
    [ -f "${CA}.crt" ] && [ -f "${CA}.key" ] || die "${CA}.crt and ${CA}.key must both be there, or neither"
    [ "$(openssl x509 -pubkey -noout -in "${CA}.crt" 2>/dev/null)" = "$(openssl pkey -pubout -in "${CA}.key" 2>/dev/null)" ] \
        || die "${CA}.key does not belong to ${CA}.crt"
    CA_STATE=kept
else
    CA_STATE=created
fi

# ── kubeadm config first: it is the only edit that can still refuse ──────────
TOKEN="$(python3 -c 'import secrets, string
a = string.ascii_lowercase + string.digits
print("".join(secrets.choice(a) for _ in range(6)) + "." + "".join(secrets.choice(a) for _ in range(16)))')"
export TOKEN
python3 - "${KCFG}" "${PKI_IP}" "${TTL}" <<'PY'
import os, re, sys
path, ip, ttl = sys.argv[1:4]
begin, end, tag = "# >>> link-mesh-keys", "# <<< link-mesh-keys", "  # link-mesh-keys"
text = open(path).read()
text = re.sub(re.escape(begin) + r".*?" + re.escape(end) + r"\n", "", text, flags=re.S)
text = "".join(l for l in text.splitlines(True) if not l.rstrip().endswith(tag.strip()))
docs = re.split(r"(?m)^---[ \t]*\n", text)
init = [i for i, d in enumerate(docs) if re.search(r"(?m)^kind: InitConfiguration\s*$", d)]
if len(init) != 1:
    sys.exit(f"ERROR: {path}: expected one InitConfiguration")
if re.search(r"(?m)^(bootstrapTokens|localAPIEndpoint):", docs[init[0]]):
    sys.exit(f"ERROR: {path}: InitConfiguration already sets bootstrapTokens or localAPIEndpoint by hand")
if len(re.findall(r"(?m)^  certSANs:[ \t]*$", text)) != 1:
    sys.exit(f"ERROR: {path}: expected one apiServer.certSANs list")
docs[init[0]] = docs[init[0]].rstrip("\n") + f"""
{begin}
bootstrapTokens:
  - token: "{os.environ['TOKEN']}"
    ttl: "{ttl}h0m0s"
    usages: [signing, authentication]
    groups: [system:bootstrappers:kubeadm:default-node-token]
localAPIEndpoint:
  advertiseAddress: {ip}
  bindPort: 6443
{end}
"""
text = "---\n".join(docs)
text = re.sub(r"(?m)^  certSANs:[ \t]*$", f"  certSANs:\n    - {ip}{tag}", text)
tmp = path + ".tmp"
with open(tmp, "w") as fh:
    fh.write(text)
os.replace(tmp, path)
PY

if [ "${CA_STATE}" = created ]; then
    mkdir -p "${PKI_DIR}/kubernetes/pki"
    openssl req -x509 -newkey rsa:3072 -nodes -sha384 -days 3650 -subj "/CN=kubernetes" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign,cRLSign" \
        -keyout "${CA}.key" -out "${CA}.crt" 2>/dev/null || die "could not create the Kubernetes CA"
fi
HASH="sha256:$(openssl x509 -pubkey -noout -in "${CA}.crt" | openssl pkey -pubin -outform der | openssl dgst -sha256 | awk '{print $NF}')"
[[ "${HASH}" =~ ^sha256:[0-9a-f]{64}$ ]] || die "could not compute the CA hash"

# The node's own address: which one the kubelet registers (it would take the router's,
# which can change), and, for a private one, the network profile that adds it.
own_address() { # DIR IP
    local net="$1/network" prof args="--node-ip=$2"
    prof="${net}/hugmesh-cluster-lan.nmconnection"
    mkdir -p "$1/kubernetes" "${net}"
    # A pod keeps the name servers it started with. The router's own go stale with its
    # addresses, and the cluster's DNS would then resolve nothing outside.
    ! ${PRIVATE} || args+=" --resolv-conf=/etc/hugmesh/pod-resolv.conf"
    printf '# from the KEYS stick (link-mesh-keys.sh): the address this node registers with\nKUBELET_EXTRA_ARGS="%s"\n' "${args}" > "$1/kubernetes/kubelet.confd"
    if ${PRIVATE}; then
        printf 'nameserver %s\n' "${RESOLVERS[@]}" > "$1/kubernetes/pod-resolv.conf"
        cat > "${prof}" <<EOF
[connection]
id=hugmesh-cluster-lan
type=ethernet
autoconnect=true
autoconnect-priority=10

[ipv4]
method=auto
address1=$2/24
dhcp-timeout=2147483647
may-fail=true

[ipv6]
method=auto
may-fail=true
EOF
    else
        rm -f "${prof}" "$1/kubernetes/pod-resolv.conf"
        rmdir "${net}" 2>/dev/null || true
    fi
}

edit() { # DIR JQ-FILTER: the common edits, then the role's own
    local pj="$1/provision.json" tmp="$1/provision.json.tmp"
    HASH="${HASH}" jq --argjson nodes "${NODES}" --arg ip "${PKI_IP}" --argjson private "${PRIVATE}" --argjson share "${SHARE}" '
        .nodes = $nodes | .mesh.pki_lan_ip = $ip | .kubernetes.bootstrap = true
        | .files = ([.files[]? | select(.dest != "/etc/conf.d/kubelet" and .dest != "/etc/hugmesh/pod-resolv.conf")]
                    + [{src: "kubernetes/kubelet.confd", dest: "/etc/conf.d/kubelet", mode: "0644", owner: "root:root"}]
                    + (if $private then [{src: "kubernetes/pod-resolv.conf", dest: "/etc/hugmesh/pod-resolv.conf", mode: "0644", owner: "root:root"}] else [] end))
        | if .tailscale.up_args then .tailscale.up_args |= (split(" ")
              | map(select(. != "" and . != "--accept-routes" and . != "--accept-routes=true" and . != "--snat-subnet-routes=false"))
              | join(" ")) else . end
        | '"$2" "${pj}" > "${tmp}"
    mv -f "${tmp}" "${pj}"      # 0600 (umask): it holds the join token
}
own_address "${PKI_DIR}" "${PKI_IP}"
edit "${PKI_DIR}" '.kubernetes.first = true | .kubernetes.config_file = "kubernetes/kubeadm-config.yaml" | .kubernetes.pki_dir = "kubernetes/pki"'
for w in "${WORKERS[@]}"; do
    own_address "${w%=*}" "${w##*=}"
    # Re-encoded: only the certificate, whatever else the file holds.
    [ ! -f "${MESH_CA}" ] || { mkdir -p "${w%=*}/certs"; openssl x509 -in "${MESH_CA}" -out "${w%=*}/certs/cluster-ca.crt"; }
    edit "${w%=*}" 'if .tailscale.up_args then .tailscale.up_args |= (split(" ")
              | map(select(startswith("--advertise-routes") | not)) | join(" ")) else . end
        | .kubernetes.join = {api_server: ($ip + ":6443"), token: env.TOKEN, ca_cert_hash: env.HASH}
        | if .hugmesh.node_labels["hugmesh.net/backend-overflow"] then
              .hugmesh.node_labels |= del(.["hugmesh.net/backend", "hugmesh.net/backend-overflow"]) else . end
        | if $share and .hugmesh.role == "frontend" and .hugmesh.node_labels["hugmesh.net/backend"] == null then
              .hugmesh.node_labels += {"hugmesh.net/backend": "true", "hugmesh.net/backend-overflow": "true"} else . end'
    [ "$(jq -r '.hugmesh.node_labels["hugmesh.net/backend-overflow"]' "${w%=*}/provision.json")" != true ] || SHARED=true
done

echo "==> Linked $((${#WORKERS[@]} + 1)) KEYS trees into one cluster (Kubernetes CA ${CA_STATE})"
jq -r '.[] | "    \(.name)  \(.ip)  \(.role)"' <<<"${NODES}"
if ${PRIVATE}; then
    echo "    The nodes set these private addresses themselves. The router needs no setup: its own"
    echo "    addresses may change. Plug all of them into the same router or switch."
else
    echo "    Give these machines exactly these addresses (static, or reserved in the router)."
fi
[ -f "${MESH_CA}" ] || echo "    NOTE: ${MESH_CA} is missing, so the workers cannot trust the VPN server and stay out of the VPN."
! ${SHARED} || echo "    The frontend machine also runs backend services (--dedicated turns that off)."
echo "    Switch them on within 15 minutes of each other, in any order. A worker made later can"
echo "    join for ${TTL}h after the control plane is up."
