#!/usr/bin/env bash
# extension-node.sh — the mesh-extension node's two phases (docs/MESH-EXTENSION.md).
#
#   extension-node.sh prepare   PID 1, before systemd: open the sealed KEYS into tmpfs,
#                               settle the token's options against the desktop's limits,
#                               mount the encrypted state and link the identity paths.
#   extension-node.sh join      a systemd unit, once tailscaled and containerd run: join
#                               the tailnet, prove an admin started this node (verified
#                               Casdoor token), kubeadm-join tainted and labelled, then the
#                               GPU throttle and the edge-AI settings.
#
# Every step fails closed: a node that cannot do a step safely stops, says which step and
# why, and never reaches the next one. Paths and commands are overridable for the offline
# tests (tests/scripts/test-mesh-extension-node.sh); the image sets none of them.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HM_EXT_LIB:-${HERE}/lib}"
# shellcheck source=lib/keys-bundle.sh
. "${LIB}/keys-bundle.sh"
# shellcheck source=lib/state-volume.sh
. "${LIB}/state-volume.sh"
# shellcheck source=lib/gpu-throttle.sh
. "${LIB}/gpu-throttle.sh"

RUN="${HM_RUN_DIR:-/run/hugmesh}"                    # tmpfs (docker run --tmpfs /run)
KEYS="${RUN}/keys"
BUNDLE="${HM_BUNDLE:-/bundle/keys.hmkeys}"
UNLOCK="${HM_UNLOCK:-/run/secrets/hugmesh_unlock}"
CIPHER="${HM_STATE_CIPHER:-/var/lib/hugmesh-state}"   # the named Docker volume (ciphertext)
PLAIN="${RUN}/state"
NODE_ENV="${RUN}/node.env"
OPTS="${RUN}/extension.effective.json"
TAILSCALE="${HM_TAILSCALE:-tailscale}"
KUBEADM="${HM_KUBEADM:-kubeadm}"
SYSTEMCTL="${HM_SYSTEMCTL:-systemctl}"
CURL="${HM_CURL:-curl}"
LOGIN_POLLS="${HM_LOGIN_POLLS:-60}"

log()  { printf '[mesh-extension %s] %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
die()  { log "STOPPED at ${STEP:-start}: $*"; exit "${2:-1}"; }
opts() { python3 "${LIB}/extension_options.py" "$@"; }

# check_cgroup_limits: the container's own cgroup v2 limits are no higher than the
# token's (after the desktop's own caps). The limits protect the desktop, so a container
# started without them (a bare `docker run`, an edited launcher) must not run.
check_cgroup_limits() {
    local cg="${HM_CGROUP_DIR:-/sys/fs/cgroup}" want_cpus want_mem quota period max
    want_cpus="$(json_get "${OPTS}" limits.cpus)"; want_mem="$(json_get "${OPTS}" limits.memory)"
    if [ -n "${want_cpus}" ]; then
        read -r quota period < "${cg}/cpu.max" 2>/dev/null || { log "no ${cg}/cpu.max: cannot read the CPU limit"; return 1; }
        if [ "${quota}" = max ] || ! python3 -c 'import sys; sys.exit(0 if int(sys.argv[1])/int(sys.argv[2]) <= float(sys.argv[3]) + 1e-6 else 1)' "${quota}" "${period}" "${want_cpus}"; then
            log "CPU limit is ${quota}/${period}, the token allows ${want_cpus} CPUs"; return 1
        fi
    fi
    if [ -n "${want_mem}" ]; then
        max="$(cat "${cg}/memory.max" 2>/dev/null)" || { log "no ${cg}/memory.max: cannot read the memory limit"; return 1; }
        if [ "${max}" = max ] || ! python3 -c 'import sys
u={"k":1<<10,"m":1<<20,"g":1<<30}; w=sys.argv[2]
sys.exit(0 if int(sys.argv[1]) <= int(w[:-1])*u[w[-1]] else 1)' "${max}" "${want_mem}"; then
            log "memory limit is ${max} bytes, the token allows ${want_mem}"; return 1
        fi
    fi
    return 0
}

prepare() {
    STEP="opening the sealed KEYS"
    mkdir -p "${KEYS}"
    hm_unseal_keys "${BUNDLE}" "${UNLOCK}" "${KEYS}" || die "the KEYS bundle did not open"
    STEP="settling the token's options with this desktop's limits"
    opts render "${KEYS}/extension.json" effective > "${OPTS}" || die "the token's options are not valid"
    STEP="checking the container runs inside the token's limits"
    check_cgroup_limits || die "the container may use more of this desktop than the token allows; start it with clients/docker-mesh-extension/mesh-extension.sh, which applies the limits"
    STEP="mounting the encrypted state"
    hm_state_open "${KEYS}/state/volume.key" "${CIPHER}" "${PLAIN}" || die "the encrypted state volume did not open"
    hm_state_link "${PLAIN}" || die "the identity paths could not be linked into the encrypted state"
    STEP="recording the node settings"
    {
        printf 'HM_LABELS=%s\n' "$(opts render "${OPTS}" labels)"
        printf 'HM_TAINTS=%s\n' "$(opts render "${OPTS}" taints)"
        opts render "${OPTS}" gpu-env
    } > "${NODE_ENV}"
    chmod 0600 "${NODE_ENV}"
    if python3 -c 'import json,sys; o=json.load(open(sys.argv[1])); sys.exit(0 if (o.get("edge_ai") or {}).get("disabled_by") else 1)' "${OPTS}"; then
        log "edge AI is OFF on this desktop: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["edge_ai"]["disabled_by"])' "${OPTS}")"
    fi
    log "prepared: KEYS in tmpfs, state encrypted, options settled"
}

json_get() { python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    d=d.get(k) if isinstance(d,dict) else None
print("" if d is None else d)' "$1" "$2"; }

# the URL's scheme://host[:port]
origin() { printf '%s\n' "$1" | sed -E 's|^([a-z]+://[^/]+).*|\1|'; }

# casdoor_admin_login: device-code login; the verified role on stdout as JSON
casdoor_admin_login() {
    local cj="${KEYS}/casdoor.json" issuer client disc dae te jwks_uri resp dc uc vu interval tr err i
    [ -f "${cj}" ] || die "the bundle has no casdoor.json: without the mesh's Casdoor no admin can approve this node" 3
    issuer="$(json_get "${cj}" issuer)"; client="$(json_get "${cj}" client_id)"
    [ -n "${issuer}" ] && [ -n "${client}" ] || die "casdoor.json names no issuer or client_id" 3
    disc="$("${CURL}" -fsS --cacert "${KEYS}/certs/cluster-ca.crt" "${issuer%/}/.well-known/openid-configuration")" \
        || die "the mesh's Casdoor (${issuer}) did not answer over TLS signed by the mesh CA" 3
    dae="$(printf '%s' "${disc}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("device_authorization_endpoint",""))')"
    te="$(printf '%s' "${disc}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("token_endpoint",""))')"
    jwks_uri="$(printf '%s' "${disc}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("jwks_uri",""))')"
    [ -n "${dae}" ] && [ -n "${te}" ] && [ -n "${jwks_uri}" ] \
        || die "Casdoor advertises no device login, token endpoint or signing keys" 3
    for u in "${dae}" "${te}" "${jwks_uri}"; do
        [ "$(origin "${u}")" = "$(origin "${issuer}")" ] || die "Casdoor's discovery points off its own origin (${u}); refusing" 3
    done
    "${CURL}" -fsS --cacert "${KEYS}/certs/cluster-ca.crt" -o "${RUN}/jwks.json" "${jwks_uri}" \
        || die "could not fetch Casdoor's signing keys" 3
    resp="$("${CURL}" -fsS --cacert "${KEYS}/certs/cluster-ca.crt" -X POST "${dae}" -d "client_id=${client}" -d "scope=openid profile")" \
        || die "Casdoor refused the device login request" 3
    dc="$(printf '%s' "${resp}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("device_code",""))')"
    uc="$(printf '%s' "${resp}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("user_code",""))')"
    vu="$(printf '%s' "${resp}" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("verification_uri_complete") or d.get("verification_uri",""))')"
    interval="$(printf '%s' "${resp}" | python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("interval",5)))')"
    [ -n "${dc}" ] || die "Casdoor returned no device code" 3
    log "════ AN ADMIN MUST APPROVE THIS NODE ════"
    log "  Open: ${vu}"
    log "  Code: ${uc}"
    log "  (sign in as a mesh admin or superadmin; any other account is refused)"
    for i in $(seq 1 "${LOGIN_POLLS}"); do
        sleep "${interval}"
        tr="$("${CURL}" -sS --cacert "${KEYS}/certs/cluster-ca.crt" -X POST "${te}" \
              -d "grant_type=urn:ietf:params:oauth:grant-type:device_code" -d "device_code=${dc}" -d "client_id=${client}" || true)"
        if printf '%s' "${tr}" | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("access_token") else 1)' 2>/dev/null; then
            (umask 077 && printf '%s' "${tr}" | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["access_token"])' > "${RUN}/token")
            python3 "${LIB}/role_gate.py" --token-file "${RUN}/token" --jwks-file "${RUN}/jwks.json" \
                --issuer "${issuer}" --client-id "${client}"
            return
        fi
        err="$(printf '%s' "${tr}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("error",""))' 2>/dev/null || true)"
        case "${err}" in authorization_pending|slow_down|"") : ;; *) die "Casdoor ended the login: ${err}" 3 ;; esac
    done
    die "no admin approved this node in time; start it again to get a new code" 3
}

join() {
    [ -s "${NODE_ENV}" ] || { STEP="checking the prepare phase"; die "the node was not prepared (no ${NODE_ENV})"; }
    # shellcheck disable=SC1090
    . "${NODE_ENV}"
    local node login authkey verdict name role tip api token hash
    node="$(json_get "${OPTS}" node)"
    STEP="joining the tailnet"
    login="$(json_get "${KEYS}/provision.json" tailscale.login_server)"
    [ -n "${login}" ] || login="$(cat "${KEYS}/login-server" 2>/dev/null || true)"
    [ -n "${login}" ] || die "no login server: the bundle names neither provision.json .tailscale.login_server nor login-server"
    # The pre-auth key goes to tailscale by file, never on a command line. tag:hugmesh is the
    # membership tag every worker carries (it grants only the pod and service networks).
    # Unlike a worker, a desktop advertises NO routes, so the mesh never routes through it,
    # and has NO Tailscale SSH: a shell in this privileged container is root on the desktop.
    # What makes it an extension (taint, labels, pools) lives in Kubernetes.
    "${TAILSCALE}" up --login-server="${login}" --authkey="file:${KEYS}/tailscale/authkey" --hostname="${node}" \
        --advertise-tags=tag:hugmesh --accept-routes --ssh=false \
        || die "tailscale up failed"
    STEP="proving an admin started this node"
    verdict="$(casdoor_admin_login)" || true
    rm -f "${RUN}/token"
    if ! printf '%s' "${verdict}" | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("ok") is True else 1)' 2>/dev/null; then
        "${TAILSCALE}" logout >/dev/null 2>&1 || true
        local why
        why="$(printf '%s' "${verdict}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reason",""))' 2>/dev/null || true)"
        die "refused: ${why:-the admin login did not complete (see above)}. This node left the tailnet and never reached the cluster" 3
    fi
    name="$(printf '%s' "${verdict}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
    role="$(printf '%s' "${verdict}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["role"])')"
    log "approved by ${name} (${role})"
    STEP="joining the cluster"
    tip="$("${TAILSCALE}" ip -4 | head -1)"
    [ -n "${tip}" ] || die "no tailnet address to give the kubelet as its node IP"
    api="$(json_get "${KEYS}/provision.json" kubernetes.join.api_server)"
    [ -n "${api}" ] || api="$(json_get "${KEYS}/provision.json" mesh.cp_dns_name):6443"
    token="$(json_get "${KEYS}/provision.json" kubernetes.join.token)"
    hash="$(json_get "${KEYS}/provision.json" kubernetes.join.ca_cert_hash)"
    case "${token}${hash}" in *REPLACE_WITH*|"") die "provision.json carries no real kubeadm join token or CA hash" ;; esac
    local admin_label
    admin_label="$(printf '%s' "${name}" | tr -c 'A-Za-z0-9_.-' '-' | cut -c1-63 | sed 's/^[^A-Za-z0-9]*//; s/[^A-Za-z0-9]*$//')"
    (umask 077 && python3 - "${api}" "${token}" "${hash}" "${node}" "${tip}" "${HM_LABELS},hugmesh.net/extension-admin=${admin_label}" "${HM_TAINTS}" > "${RUN}/join.yaml" <<'PY'
import json, sys
api, token, h, node, ip, labels, taint = sys.argv[1:8]
key, rest = taint.split("=", 1); value, effect = rest.split(":", 1)
cfg = {
    "apiVersion": "kubeadm.k8s.io/v1beta4", "kind": "JoinConfiguration",
    "discovery": {"bootstrapToken": {"apiServerEndpoint": api, "token": token, "caCertHashes": [h]}},
    "nodeRegistration": {
        "name": node,
        "taints": [{"key": key, "value": value, "effect": effect}],
        "kubeletExtraArgs": [{"name": "node-ip", "value": ip}, {"name": "node-labels", "value": labels}],
    },
}
print(json.dumps(cfg, indent=2))  # JSON is valid YAML
PY
    )
    if [ -f "${HM_KUBELET_CONF:-/etc/kubernetes/kubelet.conf}" ]; then
        log "already joined (kubelet.conf in the encrypted state); not joining again"
    else
        "${KUBEADM}" join --config "${RUN}/join.yaml" || die "kubeadm join failed against ${api}"
    fi
    rm -f "${RUN}/join.yaml"
    STEP="the GPU and edge AI"
    local ai share vram state
    ai="$(json_get "${OPTS}" edge_ai.enabled)"
    if [ "${ai}" = "True" ]; then
        share="$(json_get "${OPTS}" gpu.share_percent)"; vram="$(json_get "${OPTS}" gpu.vram_mib)"
        if state="$(hm_gpu_throttle "${share}" "${vram}")"; then
            # Ollama listens on the node address only: tailnet peers cannot reach a node's own
            # address (the mesh ACL allows only the pod and service networks), so the only way
            # in is the agent-GPU pool proxy pod on this node, which requires mesh-CA mTLS.
            { opts render "${OPTS}" ollama-env; hm_gpu_client_env
              printf 'HUGMESH_GPU_STATE=%s\nOLLAMA_HOST=%s:11434\n' "${state}" "${tip}"; } > "${RUN}/ollama.env"
            # the agent-GPU pool proxy pod (uid 101) presents the node certificate and checks
            # callers against the mesh CA: its own copy, on tmpfs, readable by that uid only
            local pt="${RUN}/pool-tls" uid="${HM_POOL_TLS_UID-101}"
            (umask 077 && mkdir -p "${pt}" && cp "${KEYS}/tls/node.crt" "${KEYS}/tls/node.key" "${pt}/" \
                && cp "${KEYS}/certs/cluster-ca.crt" "${pt}/cluster-ca.crt") || die "could not stage the pool proxy's certificate"
            chmod 0400 "${pt}/node.crt" "${pt}/node.key" "${pt}/cluster-ca.crt"; chmod 0500 "${pt}"
            if [ -n "${uid}" ]; then chown "${uid}:${uid}" "${pt}" "${pt}/node.crt" "${pt}/node.key" "${pt}/cluster-ca.crt" || die "could not give the pool proxy (uid ${uid}) its certificate"; fi
            if "${SYSTEMCTL}" start hugmesh-ollama.service; then
                log "edge AI on: GPU ${state}; Ollama serves the mesh once an admin adds this node to the agent-GPU pool"
            else
                rm -f "${RUN}/ollama.env"; hm_gpu_stop
                log "edge AI stays OFF: Ollama did not start"
            fi
        else
            rm -f "${RUN}/ollama.env"
            log "edge AI stays OFF: the GPU could not be held to the token's ${share}% share (see above)"
        fi
    fi
    log "joined as ${node}, tainted: nothing runs here until an admin adds it to a pool"
}

case "${1:-}" in
    prepare) prepare ;;
    join) join ;;
    *) echo "usage: extension-node.sh prepare|join" >&2; exit 2 ;;
esac
