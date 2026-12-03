#!/usr/bin/env bash
# test-mesh-extension-node.sh — the extension node's two phases end to end
# (clients/docker-mesh-extension/extension-node.sh, docs/MESH-EXTENSION.md).
#
# OFFLINE: bash, GNU tar, OpenSSL 3, python3. A real bundle is sealed; the role gate is the
# real one against real RS256 tokens. tailscale, Casdoor (behind a curl stub), gocryptfs,
# MPS and kubeadm are stateful stubs that record what they were asked.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
EXT="${REPO}/clients/docker-mesh-extension"
for t in openssl tar python3; do
  command -v "$t" >/dev/null 2>&1 || { echo "  FAIL ${t} is required (refusing to skip)"; exit 2; }
done
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

ISSUER="https://casdoor.mesh.example"; CLIENT="app-mesh-extension"
AUTHKEY="tskey-auth-kNODETESTonly0123456789abcdef"

# ── the mesh: a CA, a KEYS folder, Casdoor's signing key and tokens ─────────────
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "${WORK}/ca.key" -out "${WORK}/ca.crt" \
  -days 30 -subj "/CN=test mesh CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
K="${WORK}/keys"; mkdir -p "${K}/tailscale" "${K}/certs"
printf '%s\n' "${AUTHKEY}" > "${K}/tailscale/authkey"
cp "${WORK}/ca.crt" "${K}/certs/cluster-ca.crt"
printf '{"issuer":"%s","client_id":"%s","domain":"mesh.example"}\n' "${ISSUER}" "${CLIENT}" > "${K}/casdoor.json"
printf '{"mesh":{"cp_dns_name":"kube-api.headnet.internal"},"tailscale":{"login_server":"https://hs.mesh.example"},"kubernetes":{"role":"worker","join":{"api_server":"","token":"abcdef.0123456789abcdef","ca_cert_hash":"sha256:%064d"}}}\n' 0 > "${K}/provision.json"

python3 - "${WORK}" "${ISSUER}" "${CLIENT}" <<'PY'
import base64, json, os, subprocess, sys
work, iss, client = sys.argv[1:4]
def b64u(b): return base64.urlsafe_b64encode(b).rstrip(b"=").decode()
def key(name):
    k = os.path.join(work, name + ".pem")
    subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", k], check=True, capture_output=True)
    mod = subprocess.run(["openssl", "rsa", "-in", k, "-noout", "-modulus"], check=True, capture_output=True).stdout.decode().strip().split("=", 1)[1]
    return k, {"kty": "RSA", "use": "sig", "kid": name, "n": b64u(bytes.fromhex(mod)), "e": "AQAB"}
k1, jwk = key("casdoor"); k2, _ = key("attacker")
json.dump({"keys": [jwk]}, open(os.path.join(work, "jwks.json"), "w"))
def tok(roles, k=k1, name="dana"):
    h = b64u(json.dumps({"alg": "RS256", "kid": "casdoor"}).encode())
    p = b64u(json.dumps({"iss": iss, "aud": [client], "exp": 4102444800, "nbf": 0, "name": name, "roles": roles}).encode())
    s = subprocess.run(["openssl", "dgst", "-sha256", "-sign", k], input=(h + "." + p).encode(), check=True, capture_output=True).stdout
    return h + "." + p + "." + b64u(s)
for f, t in (("tok-admin", tok(["hugmesh/ROLE_ADMIN"])), ("tok-user", tok(["hugmesh/ROLE_USER"], name="eve")),
             ("tok-forged", tok(["hugmesh/ROLE_ADMIN"], k=k2))):
    open(os.path.join(work, f), "w").write(json.dumps({"access_token": t, "token_type": "Bearer"}))
PY

# ── stubs ──────────────────────────────────────────────────────────────────────
B="${WORK}/bin"; mkdir -p "${B}"
cat > "${B}/tailscale" <<'SH'
#!/bin/sh
echo "$*" >> "${STUB_LOG}/tailscale"
case "$1" in up) exit 0;; ip) echo 100.64.0.7;; logout) touch "${STUB_LOG}/logged-out";; esac
SH
cat > "${B}/systemctl" <<'SH'
#!/bin/sh
echo "$*" >> "${STUB_LOG}/systemctl"
[ "${OLLAMA_FAILS:-0}" = 1 ] && exit 1
exit 0
SH
cat > "${B}/kubeadm" <<'SH'
#!/bin/sh
echo "$*" >> "${STUB_LOG}/kubeadm"
[ "$1" = join ] && [ "$2" = --config ] && cp "$3" "${STUB_LOG}/join.yaml"
exit 0
SH
# curl: answers Casdoor's discovery, keys, device and token endpoints; insists on --cacert
cat > "${B}/curl" <<'SH'
#!/bin/sh
echo "$*" >> "${STUB_LOG}/curl"
out=""; url=""; cacert=0
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift;; --cacert) cacert=1; shift;; -d|-X) shift;; -*) ;; *) url="$1";; esac; shift
done
[ "${cacert}" = 1 ] || { echo "curl stub: no --cacert" >&2; exit 60; }
case "${url}" in
  */.well-known/openid-configuration) body="$(cat "${CASDOOR_DISC}")";;
  */jwks) body="$(cat "${CASDOOR_JWKS}")";;
  */device) body='{"device_code":"dc1","user_code":"WXYZ-1234","verification_uri":"https://casdoor.mesh.example/device","interval":0}';;
  */token) n=$(cat "${STUB_LOG}/polls" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "${STUB_LOG}/polls"
           if [ "$n" -lt 2 ]; then body='{"error":"authorization_pending"}'; else body="$(cat "${CASDOOR_TOKEN}")"; fi;;
  *) exit 22;;
esac
if [ -n "${out}" ]; then printf '%s' "${body}" > "${out}"; else printf '%s' "${body}"; fi
SH
cat > "${B}/gocryptfs" <<'SH'
#!/bin/sh
init=0; pf=""; args=""
while [ $# -gt 0 ]; do case "$1" in -init) init=1;; -q) ;; -passfile) pf="$2"; shift;; *) args="${args} $1";; esac; shift; done
set -- ${args}
if [ "${init}" = 1 ]; then cp "${pf}" "$1/gocryptfs.conf"; exit 0; fi
[ "$(cat "$1/gocryptfs.conf")" = "$(cat "${pf}")" ] || exit 12
touch "$2/.mounted"
SH
printf '#!/bin/sh\n[ -e "$1/.mounted" ]\n' > "${B}/is-mounted"
printf '#!/bin/sh\necho tmpfs\n' > "${B}/fstype"
printf '#!/bin/sh\n[ -n "${SMI_GPUS:-}" ] || exit 9\nfor g in ${SMI_GPUS}; do echo "$g"; done\n' > "${B}/nvidia-smi"
cat > "${B}/mps" <<'SH'
#!/bin/sh
st="${STUB_LOG}/mps"; mkdir -p "$st"
if [ "${1:-}" = "-d" ]; then touch "$st/running"; exit 0; fi
[ -e "$st/running" ] || exit 1
read -r cmd a b
case "$cmd" in
  set_default_active_thread_percentage) [ "${MPS_IGNORE:-0}" = 1 ] || echo "$a" > "$st/share" ;;
  get_default_active_thread_percentage) [ -e "$st/share" ] && echo "$(cat "$st/share").0" || echo "100.0" ;;
  set_default_device_pinned_mem_limit) echo "$b" > "$st/mem$a" ;;
  get_default_device_pinned_mem_limit) cat "$st/mem$a" 2>/dev/null || echo "0M" ;;
  quit) rm -f "$st/running" ;;
esac
SH
chmod +x "${B}/"*
printf '{"issuer":"%s","device_authorization_endpoint":"%s/device","token_endpoint":"%s/token","jwks_uri":"%s/jwks"}' \
  "${ISSUER}" "${ISSUER}" "${ISSUER}" "${ISSUER}" > "${WORK}/disc.json"
printf '{"issuer":"%s","device_authorization_endpoint":"%s/device","token_endpoint":"%s/token","jwks_uri":"https://keys.attacker.example/jwks"}' \
  "${ISSUER}" "${ISSUER}" "${ISSUER}" > "${WORK}/disc-offsite.json"

# seal the token once, with edge AI on a 30% GPU share
( . "${EXT}/lib/keys-bundle.sh"; hm_seal_keys "${K}" "${WORK}/sealed" "${WORK}/ca.crt" "${WORK}/ca.key" desk-7 \
    --edge-ai --gpu all --gpu-share 30 --memory 12g ) >/dev/null 2>&1 || { echo "  FAIL could not seal the test bundle"; exit 2; }

# can this host make real symlinks? (Git Bash without developer mode copies instead)
mkdir -p "${WORK}/lp"; ln -s "${WORK}/lp" "${WORK}/lq" 2>/dev/null; SYMLINKS=0; [ -L "${WORK}/lq" ] && SYMLINKS=1

# node <script> <case> [VAR=value ...] -- <phase...>: one fresh node, phases run in order
node() {
  local script="$1" c="$2"; shift 2
  local envs=(); while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  local n="${WORK}/n-${c}"; rm -rf "${n}"; mkdir -p "${n}/run" "${n}/cipher" "${n}/log" "${n}/root" "${n}/cg"
  echo "max 100000" > "${n}/cg/cpu.max"; echo "${CG_MEM:-12884901888}" > "${n}/cg/memory.max"
  local phase; RC=0
  for phase in "$@"; do
    env HM_EXT_LIB="${EXT}/lib" HM_RUN_DIR="${n}/run" HM_BUNDLE="${WORK}/sealed/keys.hmkeys" HM_UNLOCK="${WORK}/sealed/unlock.pem" \
        HM_STATE_CIPHER="${n}/cipher" HM_STATE_ROOT="${n}/root" HM_CGROUP_DIR="${n}/cg" HM_KUBELET_CONF="${n}/root/etc/kubernetes/kubelet.conf" \
        HM_TAILSCALE="${B}/tailscale" HM_KUBEADM="${B}/kubeadm" HM_SYSTEMCTL="${B}/systemctl" HM_POOL_TLS_UID= HM_CURL="${B}/curl" HM_LOGIN_POLLS=3 \
        HM_FSTYPE_CMD="${B}/fstype" HM_GOCRYPTFS="${B}/gocryptfs" HM_MOUNTPOINT_CMD="${B}/is-mounted" HM_FUSE_DEV="${B}/fstype" \
        HM_NVIDIA_SMI="${B}/nvidia-smi" HM_MPS_CONTROL="${B}/mps" HM_MPS_PIPE_DIR="${n}/mps-pipe" HM_MPS_LOG_DIR="${n}/mps-log" HM_DRI_DIR="${n}/no-dri" \
        STUB_LOG="${n}/log" CASDOOR_DISC="${WORK}/disc.json" CASDOOR_JWKS="${WORK}/jwks.json" CASDOOR_TOKEN="${WORK}/tok-admin" SMI_GPUS=0 \
        "${envs[@]}" bash "${script}" "${phase}" >> "${n}/out" 2>&1 || { RC=$?; break; }
  done
  N="${n}"
}

suite() {
  local s="$1"
  # 1. an admin starts it: the whole path
  node "${s}" admin -- prepare join
  if [ "${RC}" -eq 0 ] && [ -s "${N}/log/join.yaml" ]; then ok "an admin's login takes the node through prepare and join"
  else bad "admin path: rc=${RC}: $(tail -5 "${N}/out")"; fi
  local j="${N}/log/join.yaml"
  grep -q '"value": "100.64.0.7"' "${j}" 2>/dev/null && ok "the kubelet's node IP is the tailnet address" || bad "node-ip not the tailnet address: $(cat "${j}" 2>/dev/null)"
  grep -q '"key": "hugmesh.net/extension"' "${j}" 2>/dev/null && grep -q '"effect": "NoSchedule"' "${j}" && ok "the node joins with the NoSchedule extension taint" || bad "no taint in the join"
  grep -q 'hugmesh.net/edge-ai=true' "${j}" 2>/dev/null && grep -q 'hugmesh.net/gpu-share=30' "${j}" && grep -q 'hugmesh.net/extension-admin=dana' "${j}" \
    && ok "labels: edge-ai, the 30% GPU share, and the admin who approved it" || bad "labels: $(grep node-labels -A1 "${j}" 2>/dev/null)"
  grep -q '"name": "desk-7"' "${j}" 2>/dev/null && ok "the node registers under the token's node name" || bad "node name"
  grep -q 'OLLAMA_NUM_PARALLEL=1' "${N}/run/ollama.env" 2>/dev/null && grep -q 'CUDA_MPS_PIPE_DIRECTORY=' "${N}/run/ollama.env" \
    && grep -q 'HUGMESH_GPU_STATE=nvidia-mps 30' "${N}/run/ollama.env" && ok "edge AI: Ollama's caps and the MPS pipe are written, the GPU held at 30%" \
    || bad "ollama.env: $(cat "${N}/run/ollama.env" 2>/dev/null)"
  if [ -s "${N}/run/pool-tls/node.crt" ] && [ -s "${N}/run/pool-tls/node.key" ] && [ -s "${N}/run/pool-tls/cluster-ca.crt" ] && cmp -s "${N}/run/pool-tls/node.crt" "${N}/run/keys/tls/node.crt"; then
    ok "the pool proxy gets its own copy of the node certificate, key and mesh CA"
  else bad "pool-tls: $(ls "${N}/run/pool-tls" 2>&1)"; fi
  grep -q 'OLLAMA_HOST=100.64.0.7:11434' "${N}/run/ollama.env" 2>/dev/null && grep -qx 'start hugmesh-ollama.service' "${N}/log/systemctl" 2>/dev/null \
    && ok "Ollama starts, listening on the node address only" || bad "ollama start: $(cat "${N}/log/systemctl" 2>/dev/null)"
  if grep -q 'advertise-tags=tag:hugmesh ' "${N}/log/tailscale" 2>/dev/null && grep -q -- '--ssh=false' "${N}/log/tailscale"      && ! grep -q -- '--advertise-routes' "${N}/log/tailscale"; then
    ok "the tailnet join: membership tag only, no advertised routes, no Tailscale SSH"
  else bad "tailscale up: $(cat "${N}/log/tailscale" 2>/dev/null)"; fi
  grep -rqF "${AUTHKEY}" "${N}/log" "${N}/out" && bad "the pre-auth key appeared on a command line or in the log" || ok "the pre-auth key is passed by file, never on a command line"
  [ ! -e "${N}/run/token" ] && [ ! -e "${N}/run/join.yaml" ] && ok "the login token and the join config (with the kubeadm token) are removed" || bad "token or join.yaml left in /run"
  [ ! -e "${N}/log/logged-out" ] && ok "an approved node stays on the tailnet" || bad "an approved node logged out"
  grep -q -- '--cacert' "${N}/log/curl" && ! grep -v -- '--cacert' "${N}/log/curl" | grep . >/dev/null && ok "every Casdoor call trusts only the mesh CA" || bad "a Casdoor call without --cacert"

  # 2. a plain user: refused, logged out, never joins the cluster
  node "${s}" user CASDOOR_TOKEN="${WORK}/tok-user" -- prepare join
  [ "${RC}" -eq 3 ] && [ -e "${N}/log/logged-out" ] && [ ! -e "${N}/log/kubeadm" ] && grep -q 'ROLE_USER' "${N}/out" \
    && ok "a plain user is refused (naming ROLE_USER), the node leaves the tailnet and never runs kubeadm" || bad "user: rc=${RC} $(tail -3 "${N}/out")"

  # 3. a forged admin token
  node "${s}" forged CASDOOR_TOKEN="${WORK}/tok-forged" -- prepare join
  [ "${RC}" -eq 3 ] && [ ! -e "${N}/log/kubeadm" ] && [ -e "${N}/log/logged-out" ] && ok "an admin token signed by another key is refused before the cluster" || bad "forged: rc=${RC}"

  # 4. discovery pointing the signing keys off Casdoor's own origin
  node "${s}" offsite CASDOOR_DISC="${WORK}/disc-offsite.json" -- prepare join
  [ "${RC}" -eq 3 ] && [ ! -e "${N}/log/kubeadm" ] && grep -q 'off its own origin' "${N}/out" && ok "signing keys served from another origin are refused" || bad "offsite jwks: rc=${RC}"

  # 5. the desktop turns its GPU off
  node "${s}" gpuoff HUGMESH_GPUS=off -- prepare join
  [ "${RC}" -eq 0 ] && [ ! -e "${N}/run/ollama.env" ] && ! grep -q 'edge-ai=true' "${N}/log/join.yaml" 2>/dev/null && grep -q 'edge AI is OFF' "${N}/out" \
    && ok "HUGMESH_GPUS=off on the desktop: the node joins without edge AI and says so" || bad "gpu off: rc=${RC} $(tail -3 "${N}/out")"

  # 6. MPS does not apply the share: the node joins, edge AI stays off
  node "${s}" mpsignored MPS_IGNORE=1 -- prepare join
  [ "${RC}" -eq 0 ] && [ ! -e "${N}/run/ollama.env" ] && grep -q 'edge AI stays OFF' "${N}/out" \
    && ok "a GPU throttle that does not take: the node joins, edge AI stays off" || bad "mps ignored: rc=${RC}"

  # 6b. Ollama does not start: edge AI off, MPS stopped
  node "${s}" ollamafails OLLAMA_FAILS=1 -- prepare join
  [ "${RC}" -eq 0 ] && [ ! -e "${N}/run/ollama.env" ] && [ ! -e "${N}/log/mps/running" ] && grep -q 'Ollama did not start' "${N}/out" \
    && ok "Ollama does not start: edge AI off, the MPS daemon stopped" || bad "ollama fails: rc=${RC}"

  # 7. a wrong unlock key stops prepare at the first step
  node "${s}" wrongkey HM_UNLOCK="${WORK}/ca.key" -- prepare join
  [ "${RC}" -ne 0 ] && grep -q 'STOPPED at opening the sealed KEYS' "${N}/out" && [ ! -e "${N}/log/tailscale" ] \
    && ok "a wrong unlock key stops the node before it touches the tailnet" || bad "wrong key: rc=${RC}"

  # 7b. the container's own limits must be within the token's (12g)
  CG_MEM=max node "${s}" nolimit -- prepare
  [ "${RC}" -ne 0 ] && grep -q "inside the token's limits" "${N}/out" && ok "a container with no memory limit is refused (the token allows 12g)" || bad "no limit: rc=${RC}"
  CG_MEM=34359738368 node "${s}" overlimit -- prepare
  [ "${RC}" -ne 0 ] && grep -q 'allows 12g' "${N}/out" && ok "a container allowed 32g is refused (the token allows 12g)" || bad "over limit: rc=${RC}"
  CG_MEM=8589934592 node "${s}" underlimit -- prepare
  [ "${RC}" -eq 0 ] && ok "a container held below the token's memory (8g) is fine" || bad "under limit: rc=${RC} $(tail -2 "${N}/out")"

  # 8. join without prepare
  node "${s}" noprep -- join
  [ "${RC}" -ne 0 ] && [ ! -e "${N}/log/tailscale" ] && ok "join refuses to run on an unprepared node" || bad "join without prepare: rc=${RC}"

  # 9. identity links point into the encrypted state
  node "${s}" links -- prepare
  if [ "${SYMLINKS}" = 0 ]; then ok "identity links (not checkable: this host's ln -s does not make symlinks)"
  elif [ "$(readlink "${N}/root/var/lib/tailscale")" = "${N}/run/state/tailscale" ]; then ok "the tailnet state lives in the encrypted volume"
  else bad "tailscale state link: $(readlink "${N}/root/var/lib/tailscale")"; fi
}

echo "== mesh-extension node, end to end =="
suite "${EXT}/extension-node.sh"

echo "-- negative controls --"
control() {
  local label="$1" m="${EXT}/.mut-${1}.sh"
  python3 - "${EXT}/extension-node.sh" "${m}" "$2" "$3" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src, encoding="utf-8").read()
if old not in s: sys.exit(1)
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
  local p0="${P}" f0="${F}"; suite "${m}" > "${WORK}/mut.out" 2>&1
  local reds; reds="$(grep -c '  FAIL ' "${WORK}/mut.out")"; P="${p0}"; F="${f0}"; rm -f "${m}"
  [ "${reds}" -gt 0 ] && ok "CONTROL ${label}: caught (${reds} red)" || bad "CONTROL ${label}: SURVIVED"
}
control no-role-check "sys.exit(0 if json.load(sys.stdin).get(\"ok\") is True else 1)' 2>/dev/null; then" "sys.exit(0)' 2>/dev/null; then"
control no-logout '        "${TAILSCALE}" logout >/dev/null 2>&1 || true
        local why' '        local why'
control no-taint '"taints": [{"key": key, "value": value, "effect": effect}],' '"taints": [],'
control lan-node-ip '"${node}" "${tip}" "${HM_LABELS}' '"${node}" "0.0.0.0" "${HM_LABELS}'
control no-cgroup-check '    check_cgroup_limits || die' '    true || die'
control origin-check '[ "$(origin "${u}")" = "$(origin "${issuer}")" ] ||' 'true ||'

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
