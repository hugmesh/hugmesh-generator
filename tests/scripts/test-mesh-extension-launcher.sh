#!/usr/bin/env bash
# test-mesh-extension-launcher.sh — the desktop launcher starts the extension node inside
# the token's limits, lowered by the desktop's own (clients/docker-mesh-extension/mesh-extension.sh).
#
# OFFLINE: bash + python3. docker is a stub that records its argv.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
EXT="${REPO}/clients/docker-mesh-extension"
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 is required"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

mkdir -p "${WORK}/tok" "${WORK}/bin"
printf 'not really a bundle\n' > "${WORK}/tok/keys.hmkeys"
printf -- '-----BEGIN PRIVATE KEY-----\nUNLOCKSECRETMATERIAL\n-----END PRIVATE KEY-----\n' > "${WORK}/unlock.pem"; chmod 600 "${WORK}/unlock.pem"
python3 "${EXT}/lib/extension_options.py" build --node desk-7 --edge-ai --gpu 0,1 --gpu-share 30 --cpus 6 --memory 12g > "${WORK}/tok/extension.public.json"
printf '#!/bin/sh\nfor a in "$@"; do printf "%%s\\n" "$a"; done > "${DOCKER_LOG}"\n' > "${WORK}/bin/docker"; chmod +x "${WORK}/bin/docker"
export DOCKER_LOG="${WORK}/docker.argv"

launch() { local script="$1"; shift; rm -f "${DOCKER_LOG}"
  env -u HUGMESH_CPUS -u HUGMESH_BUILD_MEMORY -u HUGMESH_GPUS HM_DOCKER="${WORK}/bin/docker" "$@" \
    bash "${script}" --bundle "${WORK}/tok/keys.hmkeys" --unlock "${WORK}/unlock.pem" > "${WORK}/out" 2>&1; RC=$?; }
has() { grep -qxF -- "$1" "${DOCKER_LOG}" 2>/dev/null; }
pair() { python3 -c 'import sys; a=open(sys.argv[1]).read().split("\n"); sys.exit(0 if any(a[i]==sys.argv[2] and a[i+1]==sys.argv[3] for i in range(len(a)-1)) else 1)' "${DOCKER_LOG}" "$1" "$2"; }

suite() {
  local s="$1"
  launch "${s}"
  [ "${RC}" -eq 0 ] && has run && ok "the launcher starts the node" || bad "start: rc=${RC}: $(cat "${WORK}/out")"
  pair --cpus 6 && pair --memory 12g && pair --memory-swap 12g && pair --gpus '"device=0,1"' \
    && ok "the token's limits reach docker: 6 CPUs, 12g with swap pinned, GPUs 0 and 1" || bad "limits: $(tr '\n' ' ' < "${DOCKER_LOG}")"
  grep -q ':/run/secrets/hugmesh_unlock:ro$' "${DOCKER_LOG}" && grep -q ':/bundle/keys.hmkeys:ro$' "${DOCKER_LOG}" \
    && ok "the bundle and the unlock key are mounted read-only" || bad "mounts"
  pair --tmpfs '/run:rw,nosuid,nodev,mode=0755' && has --privileged && pair --hostname desk-7 \
    && ok "/run is a tmpfs (the KEYS open there), the node is named desk-7" || bad "tmpfs/hostname"
  grep -q 'UNLOCKSECRETMATERIAL' "${DOCKER_LOG}" && bad "the unlock key's content reached docker's argv" || ok "the unlock key is passed as a file, never as content"

  launch "${s}" HUGMESH_BUILD_MEMORY=8g HUGMESH_CPUS=2
  pair --memory 8g && pair --cpus 2.0 && ok "the desktop's lower limits win (2 CPUs, 8g)" || bad "desktop caps: $(tr '\n' ' ' < "${DOCKER_LOG}")"
  launch "${s}" HUGMESH_BUILD_MEMORY=64g
  pair --memory 12g && ok "the desktop cannot raise the token's memory (64g asked, 12g given)" || bad "raised memory"
  launch "${s}" HUGMESH_GPUS=off
  ! has --gpus && ok "HUGMESH_GPUS=off: no GPU is given to the container" || bad "gpu off still passed --gpus"

  mv "${WORK}/tok/extension.public.json" "${WORK}/pub.bak"; launch "${s}"
  [ "${RC}" -ne 0 ] && [ ! -e "${DOCKER_LOG}" ] && ok "no extension.public.json: refused, nothing started" || bad "no public json: rc=${RC}"
  mv "${WORK}/pub.bak" "${WORK}/tok/extension.public.json"
  rm -f "${DOCKER_LOG}"; env HM_DOCKER="${WORK}/bin/docker" bash "${s}" --bundle "${WORK}/tok/keys.hmkeys" --unlock "${WORK}/missing.pem" >/dev/null 2>&1
  [ "$?" -ne 0 ] && [ ! -e "${DOCKER_LOG}" ] && ok "a missing unlock key: refused, nothing started" || bad "missing unlock"
  rm -f "${DOCKER_LOG}"; env HM_DOCKER="${WORK}/bin/docker" bash "${s}" --stop >/dev/null 2>&1
  has rm && has -f && ok "--stop removes the container (the encrypted state volume is kept)" || bad "stop"
}

echo "== mesh-extension launcher =="
suite "${EXT}/mesh-extension.sh"
echo "-- negative controls --"
control() {
  local label="$1" m="${EXT}/.mut-launch-${1}.sh"
  python3 - "${EXT}/mesh-extension.sh" "${m}" "$2" "$3" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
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
control no-limits '    ${LIMITS[@]+"${LIMITS[@]}"} "${IMAGE}"' '    "${IMAGE}"'
control unlock-writable ':/run/secrets/hugmesh_unlock:ro"' ':/run/secrets/hugmesh_unlock"'
echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
