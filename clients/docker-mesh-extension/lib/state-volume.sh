# shellcheck shell=bash
# state-volume.sh — the extension node's encrypted state volume (gocryptfs over FUSE).
#
# WHAT IS ENCRYPTED: the node's IDENTITY, the files that would let a copy of the Docker
# volume pose as this node: the tailnet state (/var/lib/tailscale), the kubelet's
# credentials (/etc/kubernetes, /var/lib/kubelet/pki) and the node's mTLS key
# (/etc/hugmesh/tls). They live in a gocryptfs folder whose ciphertext is the named
# Docker volume; its key is state/volume.key from the sealed KEYS bundle, so the volume
# alone, or the volume plus the bundle without its unlock key, opens nothing.
#
# WHAT IS NOT: containerd's image store and the pods' volumes. containerd's overlay
# snapshotter and the kubelet's bind mounts do not work on a FUSE filesystem, and they
# hold no node secret (Kubernetes keeps pod Secrets on tmpfs). They stay on a plain volume.
#
# There is NO unencrypted fallback: without gocryptfs, /dev/fuse or a usable key the
# node does not start. An existing volume is only ever MOUNTED, never re-initialised:
# initialising again would replace the node's identity with an empty one.
#
# Test seams (never set in the container): HM_GOCRYPTFS, HM_FUSE_DEV, HM_MOUNTPOINT_CMD.

_hm_state_fail() { printf 'state-volume: %s\n' "$*" >&2; return 1; }

_hm_is_mountpoint() {
    if [ -n "${HM_MOUNTPOINT_CMD:-}" ]; then ${HM_MOUNTPOINT_CMD} "$1"; return; fi
    mountpoint -q "$1"
}

# hm_state_open <volume.key> <cipher-dir> <plain-dir>
hm_state_open() {
    local key="${1:-}" cipher="${2:-}" plain="${3:-}"
    local gcf="${HM_GOCRYPTFS:-gocryptfs}" fuse="${HM_FUSE_DEV:-/dev/fuse}"
    command -v "${gcf}" >/dev/null 2>&1 \
        || { _hm_state_fail "gocryptfs is not installed: the node state cannot be encrypted, and there is no unencrypted fallback"; return 1; }
    [ -e "${fuse}" ] \
        || { _hm_state_fail "${fuse} is missing: run the container with --device /dev/fuse (the state volume is encrypted with FUSE; there is no unencrypted fallback)"; return 1; }
    [ -f "${key}" ] && grep -Eq '^[0-9a-f]{64}$' "${key}" \
        || { _hm_state_fail "no usable state key at ${key} (the sealed KEYS bundle carries it as state/volume.key)"; return 1; }
    [ -d "${cipher}" ] || { _hm_state_fail "no state volume at ${cipher} (mount the named Docker volume there)"; return 1; }
    mkdir -p "${plain}" || return 1
    if [ -n "$(ls -A "${plain}" 2>/dev/null)" ]; then
        _hm_state_fail "${plain} already holds files: state written there before the encrypted volume is mounted would sit on a disk in the clear"; return 1
    fi
    if [ ! -f "${cipher}/gocryptfs.conf" ]; then
        if [ -n "$(ls -A "${cipher}" 2>/dev/null)" ]; then
            _hm_state_fail "${cipher} holds files but no gocryptfs.conf: it is not this node's encrypted state; refusing to initialise over it"; return 1
        fi
        "${gcf}" -init -q -passfile "${key}" "${cipher}" >/dev/null 2>&1 \
            || { _hm_state_fail "could not initialise the encrypted state volume"; return 1; }
    fi
    local rc=0
    "${gcf}" -q -passfile "${key}" "${cipher}" "${plain}" >/dev/null 2>&1 || rc=$?
    if [ "${rc}" -eq 12 ]; then
        _hm_state_fail "the state volume does not open with this bundle's key: it belongs to another bundle. Refusing; it is never re-initialised (that would destroy this node's identity). Use the bundle it was made with, or a new empty volume"; return 1
    fi
    [ "${rc}" -eq 0 ] || { _hm_state_fail "gocryptfs could not mount the state volume (exit ${rc})"; return 1; }
    _hm_is_mountpoint "${plain}" \
        || { _hm_state_fail "${plain} is not a mount after gocryptfs returned: refusing to write state to the plain disk"; return 1; }
    mkdir -p "${plain}/tailscale" "${plain}/kubernetes" "${plain}/kubelet-pki" "${plain}/tls"
    chmod 0700 "${plain}" "${plain}/tailscale" "${plain}/kubernetes" "${plain}/kubelet-pki" "${plain}/tls"
    return 0
}

# hm_state_link <plain-dir>: point the node's identity paths into the encrypted folder.
# A path that already exists as a real folder is refused, never merged or overwritten.
# HM_STATE_ROOT prefixes the system paths (tests only; "" in the container).
hm_state_link() {
    local plain="$1" root="${HM_STATE_ROOT:-}" pair src dst
    for pair in "tailscale:/var/lib/tailscale" "kubernetes:/etc/kubernetes" \
                "kubelet-pki:/var/lib/kubelet/pki" "tls:/etc/hugmesh/tls"; do
        src="${plain}/${pair%%:*}"; dst="${root}${pair#*:}"
        if [ -L "${dst}" ]; then
            [ "$(readlink "${dst}")" = "${src}" ] && continue
            _hm_state_fail "${dst} links somewhere else ($(readlink "${dst}"))"; return 1
        fi
        if [ -e "${dst}" ]; then
            if [ -d "${dst}" ] && [ -z "$(ls -A "${dst}")" ]; then rmdir "${dst}"
            else _hm_state_fail "${dst} already exists outside the encrypted state; refusing to shadow it"; return 1; fi
        fi
        mkdir -p "$(dirname "${dst}")" && ln -s "${src}" "${dst}" || return 1
    done
}

# hm_state_close <plain-dir>
hm_state_close() {
    _hm_is_mountpoint "$1" || return 0
    fusermount -u "$1" 2>/dev/null || umount "$1"
}
