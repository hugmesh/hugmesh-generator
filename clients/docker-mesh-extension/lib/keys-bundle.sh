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

#: files an extension node cannot join without (relative to the KEYS root)
HM_BUNDLE_REQUIRED=(provision.json tailscale/authkey certs/cluster-ca.crt state/volume.key)

_hm_bundle_fail() { printf 'keys-bundle: %s\n' "$*" >&2; return 1; }

# hm_seal_keys <keys-dir> <out-dir>
#   Writes <out-dir>/keys.hmkeys and <out-dir>/unlock.pem. <out-dir> must not exist
#   yet or be empty, and must not sit inside <keys-dir>.
hm_seal_keys() {
    local src="${1:-}" out="${2:-}"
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
    local stage rc
    stage="$(umask 077 && mktemp -d)" || return 1
    _hm_seal_staged "${src_abs}" "${out_abs}" "${stage}"; rc=$?
    rm -rf "${stage}"          # the staged plaintext copy, on every path
    return "${rc}"
}

# the body of hm_seal_keys, working in a private staging folder the caller removes
_hm_seal_staged() {
    local src_abs="$1" out_abs="$2" stage="$3"
    (umask 077 && cp -R "${src_abs}/." "${stage}/keys") || { _hm_bundle_fail "could not stage the KEYS folder"; return 1; }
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
    chmod 0600 "${out_abs}/unlock.pem"
    chmod 0644 "${out_abs}/keys.hmkeys"
    return 0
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
    return 0
}
