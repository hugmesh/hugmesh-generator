# shellcheck shell=bash
# keys-bundle.sh — seal and unseal a mesh-extension KEYS folder.
#
# Sourced by scripts/seal-mesh-extension-keys.sh (on the generator host) and by the
# extension node's entrypoint (in the container). Needs only bash, tar and OpenSSL 3.
#
# THE BUNDLE. A mesh-extension node's KEYS folder (scripts/gen-provision-keys.sh -r
# mesh-extension) holds a tailnet pre-auth key, a kubeadm join token and the node's
# private keys. Handing that folder around in the clear is how a copied USB stick or a
# shared drive becomes a node on someone else's mesh. Sealed, it travels as two parts:
#
#   keys.hmkeys   the folder as a tar, encrypted with CMS AuthEnvelopedData (RFC 5083),
#                 AES-256-GCM, to one recipient: an EC P-384 key made for this bundle.
#                 Any changed byte fails the GCM tag and nothing is extracted.
#   unlock.pem    that recipient's private key and certificate (mode 0600). It is the
#                 only thing that opens the bundle, so it is delivered SEPARATELY (a
#                 Docker secret, a password manager entry), never next to the bundle.
#
# Sealing also adds state/volume.key (32 random bytes, hex): the key of the node's
# encrypted state volume. It exists only inside the bundle, so a copied Docker volume
# is unreadable without the bundle AND its unlock key.
#
# A mesh CA private key is refused: an extension node needs the CA certificate to
# trust the mesh, never the key that could mint identities for it.

#: this library's folder (extension_options.py sits next to it)
HM_BUNDLE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

#: the agent-GPU pool Service the node's certificate also serves as
#: (specs/cluster/manifests/edge-ai/agent-gpu-pool.yaml)
HM_POOL_SERVICE="hugmesh-agent-gpu-pool.hugmesh-inference.svc"

#: files an extension node cannot join without (relative to the KEYS root)
HM_BUNDLE_REQUIRED=(provision.json tailscale/authkey certs/cluster-ca.crt state/volume.key tls/node.crt tls/node.key extension.json)

_hm_bundle_fail() { printf 'keys-bundle: %s\n' "$*" >&2; return 1; }

# hm_fill_join <join-dir> <keys-dir>
#   Puts what hugmesh-extension-keys collected on the control-plane node (join.json,
#   authkey, cluster-ca.crt) into a KEYS folder. Refuses expired details, and a KEYS
#   folder that already trusts another mesh's CA.
hm_fill_join() {
    local join="${1:-}" keys="${2:-}" f a b
    for f in join.json authkey cluster-ca.crt; do
        [ -s "${join}/${f}" ] || { _hm_bundle_fail "${join} has no ${f}: collect it with 'sudo hugmesh-extension-keys' on the control-plane node"; return 1; }
    done
    [ -f "${keys}/provision.json" ] || { _hm_bundle_fail "the KEYS folder has no provision.json"; return 1; }
    b="$(openssl x509 -in "${join}/cluster-ca.crt" -noout -fingerprint -sha256 2>/dev/null)"
    [ -n "${b}" ] || { _hm_bundle_fail "${join}/cluster-ca.crt is not a certificate"; return 1; }
    if [ -s "${keys}/certs/cluster-ca.crt" ]; then
        a="$(openssl x509 -in "${keys}/certs/cluster-ca.crt" -noout -fingerprint -sha256 2>/dev/null)"
        [ "${a}" = "${b}" ] || { _hm_bundle_fail "the KEYS folder and ${join} are from two different meshes (their cluster-ca.crt differ)"; return 1; }
    fi
    (umask 077 && python3 - "${join}/join.json" "${keys}" <<'PY') || { _hm_bundle_fail "the join details in ${join} cannot be used"; return 1; }
import json, os, re, sys, time
join, keys = sys.argv[1:3]
try:
    with open(join) as fh: j = json.load(fh)
    want = {"api_server": r"[A-Za-z0-9.:_\[\]-]+", "token": r"[a-z0-9]{6}\.[a-z0-9]{16}",
            "ca_cert_hash": r"sha256:[0-9a-f]{64}", "login_server": r"https?://\S+"}
    for k, rx in want.items():
        if not isinstance(j.get(k), str) or not re.fullmatch(rx, j[k]):
            sys.exit("keys-bundle: join.json has no valid %s" % k)
    c = j["casdoor"]
    if not (c["issuer"] and c["client_id"]): raise KeyError("casdoor")
    if j["expires"] <= time.time():
        sys.exit("keys-bundle: these join details have expired; collect new ones on the control-plane node")
except (ValueError, KeyError, TypeError) as e:
    sys.exit("keys-bundle: join.json is not complete (%s)" % type(e).__name__)
path = os.path.join(keys, "provision.json")
with open(path) as fh: p = json.load(fh)
p.setdefault("tailscale", {})["login_server"] = j["login_server"]
p.setdefault("kubernetes", {}).setdefault("join", {}).update({k: j[k] for k in ("api_server", "token", "ca_cert_hash")})
with open(path, "w") as fh: json.dump(p, fh, indent=2)
with open(os.path.join(keys, "casdoor.json"), "w") as fh: json.dump(c, fh)
PY
    (umask 077 && mkdir -p "${keys}/tailscale" "${keys}/certs" \
        && cp "${join}/authkey" "${keys}/tailscale/authkey" \
        && cp "${join}/cluster-ca.crt" "${keys}/certs/cluster-ca.crt") || { _hm_bundle_fail "could not fill the KEYS folder"; return 1; }
}

# hm_seal_keys <keys-dir> <out-dir> <ca.crt> <ca.key> <node-name> [option flags]
#   Writes <out-dir>/keys.hmkeys and <out-dir>/unlock.pem. <out-dir> must not exist
#   yet or be empty, and must not sit inside <keys-dir>. <ca.crt>/<ca.key> are the mesh
#   CA (the one the KEYS folder carries as certs/cluster-ca.crt): they issue the node's
#   mTLS client certificate, tls/node.{crt,key}, for <node-name>. The CA key itself
#   never enters the bundle.
hm_seal_keys() {
    local src="${1:-}" out="${2:-}" ca_crt="${3:-}" ca_key_in="${4:-}" node="${5:-}"; shift 5 2>/dev/null || set --
    [ -n "${src}" ] && [ -d "${src}" ] || { _hm_bundle_fail "no KEYS folder at '${src}'"; return 1; }
    [ -n "${out}" ] || { _hm_bundle_fail "no output folder given"; return 1; }
    local src_abs out_abs
    src_abs="$(cd "${src}" && pwd -P)"
    mkdir -p "${out}" || return 1
    out_abs="$(cd "${out}" && pwd -P)"
    case "${out_abs}/" in "${src_abs}/"*) _hm_bundle_fail "the output folder is inside the KEYS folder: the bundle would contain itself"; return 1 ;; esac
    if [ -n "$(ls -A "${out_abs}" 2>/dev/null)" ]; then
        _hm_bundle_fail "${out_abs} is not empty: refusing to overwrite an existing bundle or unlock key"; return 1
    fi
    # an extension node never carries a key that can sign for the mesh
    local ca_key
    ca_key="$(cd "${src_abs}" && find . -type f \( -name 'cluster-ca.key' -o -name 'ca.key' -o -name '*-ca.key' \) | sed 's|^\./||' | head -1)"
    if [ -n "${ca_key}" ]; then
        _hm_bundle_fail "${ca_key} is a CA private key: a mesh-extension bundle must not carry it (remove it; the node needs only certs/cluster-ca.crt)"; return 1
    fi
    # the node certificate's issuer must be THIS mesh's CA, and the key must be its key
    [ -f "${ca_crt}" ] && [ -f "${ca_key_in}" ] \
        || { _hm_bundle_fail "the mesh CA certificate and key are needed to issue the node's mTLS certificate (got '${ca_crt}', '${ca_key_in}')"; return 1; }
    printf '%s' "${node}" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' \
        || { _hm_bundle_fail "node name '${node}' is not a DNS label (a-z, 0-9, '-', at most 63)"; return 1; }
    [ -f "${src_abs}/certs/cluster-ca.crt" ] || { _hm_bundle_fail "the KEYS folder has no certs/cluster-ca.crt"; return 1; }
    local want have
    want="$(openssl x509 -in "${src_abs}/certs/cluster-ca.crt" -noout -fingerprint -sha256 2>/dev/null)"
    have="$(openssl x509 -in "${ca_crt}" -noout -fingerprint -sha256 2>/dev/null)"
    if [ -z "${have}" ] || [ "${have}" != "${want}" ]; then
        _hm_bundle_fail "${ca_crt} is not the mesh CA this KEYS folder trusts (certs/cluster-ca.crt): the node certificate would not verify"; return 1
    fi
    if [ "$(openssl x509 -in "${ca_crt}" -noout -pubkey 2>/dev/null)" != "$(openssl pkey -in "${ca_key_in}" -pubout 2>/dev/null)" ]; then
        _hm_bundle_fail "${ca_key_in} is not the private key of ${ca_crt}"; return 1
    fi
    local stage rc
    stage="$(umask 077 && mktemp -d)" || return 1
    _hm_seal_staged "${src_abs}" "${out_abs}" "${stage}" "${ca_crt}" "${ca_key_in}" "${node}" "$@"; rc=$?
    rm -rf "${stage}"          # the staged plaintext copy, on every path
    return "${rc}"
}

# the body of hm_seal_keys, working in a private staging folder the caller removes
_hm_seal_staged() {
    local src_abs="$1" out_abs="$2" stage="$3" ca_crt="$4" ca_key_in="$5" node="$6"; shift 6
    (umask 077 && cp -R "${src_abs}/." "${stage}/keys") || { _hm_bundle_fail "could not stage the KEYS folder"; return 1; }
    hm_issue_node_cert "${stage}/keys/tls" "${ca_crt}" "${ca_key_in}" "${node}" "${stage}" || return 1
    # the token's options (edge AI, GPU and its throttle, limits): validated now and again in the node
    python3 "${HM_BUNDLE_LIB_DIR}/extension_options.py" build --node "${node}" "$@" > "${stage}/keys/extension.json" \
        || { _hm_bundle_fail "the token options were refused (see above)"; return 1; }
    mkdir -p "${stage}/keys/state"
    if [ ! -s "${stage}/keys/state/volume.key" ]; then
        (umask 077 && openssl rand -hex 32 > "${stage}/keys/state/volume.key") || { _hm_bundle_fail "openssl rand failed"; return 1; }
    fi
    local f
    for f in "${HM_BUNDLE_REQUIRED[@]}"; do
        [ -s "${stage}/keys/${f}" ] || { _hm_bundle_fail "the KEYS folder has no ${f}: an extension node cannot join without it"; return 1; }
    done
    # the unlock key: made for this bundle only
    (umask 077 && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
        -keyout "${stage}/unlock.key" -out "${stage}/unlock.crt" -days 3650 \
        -subj "/CN=hugmesh-mesh-extension-keys" >/dev/null 2>&1) \
        || { _hm_bundle_fail "could not make the unlock key"; return 1; }
    (cd "${stage}/keys" && tar -cf - --owner=0 --group=0 --numeric-owner . > "${stage}/keys.tar") \
        || { _hm_bundle_fail "could not pack the KEYS folder"; return 1; }
    openssl cms -encrypt -binary -aes-256-gcm -in "${stage}/keys.tar" -outform DER \
        -out "${out_abs}/keys.hmkeys" "${stage}/unlock.crt" \
        || { _hm_bundle_fail "encryption failed"; rm -f "${out_abs}/keys.hmkeys"; return 1; }
    (umask 077 && cat "${stage}/unlock.key" "${stage}/unlock.crt" > "${out_abs}/unlock.pem") \
        || { _hm_bundle_fail "could not write unlock.pem"; rm -f "${out_abs}/keys.hmkeys"; return 1; }
    # the options in the clear, for the launcher's docker limits before the bundle is opened.
    # Not a secret, and not trusted: the node checks its real cgroup limits against the
    # sealed copy, so an edited public file cannot give the mesh more of the desktop.
    cp "${stage}/keys/extension.json" "${out_abs}/extension.public.json"
    chmod 0600 "${out_abs}/unlock.pem"
    chmod 0644 "${out_abs}/keys.hmkeys" "${out_abs}/extension.public.json"
    return 0
}

# hm_issue_node_cert <tls-dir> <ca.crt> <ca.key> <node-name> <scratch-dir>
#   A fresh EC P-384 key and a client certificate for <node-name>, signed by the mesh CA,
#   valid 397 days: tls/node.key (0600) and tls/node.crt. Client auth only.
hm_issue_node_cert() {
    local tls="$1" ca_crt="$2" ca_key="$3" node="$4" tmp="$5"
    (umask 077 && mkdir -p "${tls}") || return 1
    # client: the node's calls to mesh services. server: the agent-GPU pool proxy on this node
    # presents it, under the node's name and the pool Service's names.
    printf '%s\n' "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature" \
        "extendedKeyUsage=clientAuth,serverAuth" \
        "subjectAltName=DNS:${node},DNS:${HM_POOL_SERVICE},DNS:${HM_POOL_SERVICE}.cluster.local" > "${tmp}/node.ext"
    (umask 077 && openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
        -keyout "${tls}/node.key" -out "${tmp}/node.csr" \
        -subj "/O=hugmesh mesh-extension/CN=${node}" >/dev/null 2>&1) \
        || { _hm_bundle_fail "could not make the node key"; return 1; }
    openssl x509 -req -in "${tmp}/node.csr" -CA "${ca_crt}" -CAkey "${ca_key}" -CAcreateserial \
        -CAserial "${tmp}/ca.srl" -days 397 -sha384 -extfile "${tmp}/node.ext" \
        -out "${tls}/node.crt" >/dev/null 2>&1 \
        || { _hm_bundle_fail "the mesh CA could not sign the node certificate"; return 1; }
    rm -f "${tmp}/node.csr" "${tmp}/node.ext" "${tmp}/ca.srl"
}

# hm_check_node_cert <keys-dir>
#   The unsealed node certificate chains to the mesh CA, matches its key, is a client
#   certificate, and is not expired.
hm_check_node_cert() {
    local k="$1"
    openssl verify -purpose sslclient -CAfile "${k}/certs/cluster-ca.crt" "${k}/tls/node.crt" >/dev/null 2>&1 \
        || { _hm_bundle_fail "tls/node.crt does not verify against the mesh CA (certs/cluster-ca.crt) as a client certificate"; return 1; }
    [ "$(openssl x509 -in "${k}/tls/node.crt" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "${k}/tls/node.key" -pubout 2>/dev/null)" ] \
        || { _hm_bundle_fail "tls/node.key is not the key of tls/node.crt"; return 1; }
    openssl x509 -in "${k}/tls/node.crt" -noout -checkend 0 >/dev/null 2>&1 \
        || { _hm_bundle_fail "tls/node.crt has expired: seal a new bundle"; return 1; }
}

# hm_check_extension <keys-dir>: extension.json is a valid set of token options.
hm_check_extension() {
    python3 "${HM_BUNDLE_LIB_DIR}/extension_options.py" check "$1/extension.json"         || { _hm_bundle_fail "extension.json in the bundle is not a valid set of token options"; return 1; }
}

# hm_fs_type <dir>: the filesystem type of <dir> (tmpfs, ramfs, ext4, ...).
# HM_FSTYPE_CMD replaces the probe in tests only; the container never sets it.
hm_fs_type() {
    if [ -n "${HM_FSTYPE_CMD:-}" ]; then ${HM_FSTYPE_CMD} "$1"; return; fi
    stat -f -c %T "$1" 2>/dev/null
}

# hm_unseal_keys <keys.hmkeys> <unlock.pem> <dest-dir>
#   Opens the bundle into <dest-dir>, which must be an EMPTY folder on tmpfs or ramfs:
#   the plaintext never touches a disk. The whole bundle is decrypted and its GCM tag
#   checked BEFORE anything is extracted, so a changed bundle or a wrong key leaves
#   <dest-dir> empty. Entries with an absolute path, a '..' component, or that are
#   links or devices are refused.
hm_unseal_keys() {
    local bundle="${1:-}" unlock="${2:-}" dest="${3:-}"
    [ -f "${bundle}" ] || { _hm_bundle_fail "no bundle at '${bundle}'"; return 1; }
    [ -f "${unlock}" ] || { _hm_bundle_fail "no unlock key at '${unlock}' (it is delivered separately from the bundle, e.g. as a Docker secret)"; return 1; }
    [ -d "${dest}" ] || { _hm_bundle_fail "no destination folder '${dest}'"; return 1; }
    if [ -n "$(ls -A "${dest}" 2>/dev/null)" ]; then
        _hm_bundle_fail "${dest} is not empty"; return 1
    fi
    local fst
    fst="$(hm_fs_type "${dest}")"
    case "${fst}" in
        tmpfs|ramfs) : ;;
        *) _hm_bundle_fail "${dest} is on '${fst:-unknown}', not tmpfs: the KEYS would be written to a disk (mount a tmpfs there)"; return 1 ;;
    esac
    local tarf="${dest}/.bundle.tar"
    if ! (umask 077 && openssl cms -decrypt -binary -inform DER -in "${bundle}" \
            -inkey "${unlock}" -recip "${unlock}" -out "${tarf}" 2>/dev/null); then
        rm -f "${tarf}"
        _hm_bundle_fail "the bundle does not open with this unlock key, or it was changed after sealing"; return 1
    fi
    # every entry: a plain file or folder, relative, no '..'
    local listing bad
    listing="$(tar -tvf - < "${tarf}" 2>/dev/null)" || { rm -f "${tarf}"; _hm_bundle_fail "the bundle is not a tar archive"; return 1; }
    bad="$(printf '%s\n' "${listing}" | awk '
        { t = substr($1, 1, 1); name = $0; sub(/^([^ ]+ +){5}/, "", name)
          if (t != "-" && t != "d") { print "a " t " entry: " name; next }
          if (name ~ /^\//) { print "an absolute path: " name; next }
          n = split(name, parts, "/"); for (i = 1; i <= n; i++) if (parts[i] == "..") { print "a .. path: " name; next } }' | head -1)"
    if [ -n "${bad}" ]; then
        rm -f "${tarf}"
        _hm_bundle_fail "the bundle holds ${bad}; refusing it"; return 1
    fi
    if ! (umask 077 && cd "${dest}" && tar -xf - --no-same-owner --no-same-permissions < "${tarf}"); then
        rm -f "${tarf}"; _hm_bundle_fail "could not extract the bundle"; return 1
    fi
    rm -f "${tarf}"
    chmod -R go-rwx "${dest}"
    local f
    for f in "${HM_BUNDLE_REQUIRED[@]}"; do
        if [ ! -s "${dest}/${f}" ]; then
            find "${dest}" -mindepth 1 -delete 2>/dev/null
            _hm_bundle_fail "the bundle has no ${f}"; return 1
        fi
    done
    if ! hm_check_node_cert "${dest}" || ! hm_check_extension "${dest}"; then
        find "${dest}" -mindepth 1 -delete 2>/dev/null; return 1
    fi
    return 0
}
