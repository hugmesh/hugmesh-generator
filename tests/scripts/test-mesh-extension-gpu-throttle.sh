#!/usr/bin/env bash
# test-mesh-extension-gpu-throttle.sh — the extension node holds its GPU to the token's
# share, or does not use it (clients/docker-mesh-extension/lib/gpu-throttle.sh).
#
# OFFLINE: bash + python3 (controls). nvidia-smi and nvidia-cuda-mps-control are stubs
# that keep state the way the daemon does: a set_* command stores a value, a get_*
# returns it, and MPS_IGNORE=1 makes the daemon accept a setting but not apply it.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
LIB="${REPO}/clients/docker-mesh-extension/lib/gpu-throttle.sh"
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 is required"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

mkdir -p "${WORK}/bin" "${WORK}/dri-none" "${WORK}/dri"; touch "${WORK}/dri/renderD128"
cat > "${WORK}/bin/nvidia-smi" <<'SH'
#!/bin/sh
[ -n "${SMI_GPUS:-}" ] || exit 9
for g in ${SMI_GPUS}; do echo "$g"; done
SH
cat > "${WORK}/bin/mps" <<'SH'
#!/bin/sh
st="${MPS_STATE}"; mkdir -p "$st"
if [ "${1:-}" = "-d" ]; then [ "${MPS_NO_START:-0}" = 1 ] && exit 1; touch "$st/running"; exit 0; fi
[ -e "$st/running" ] || exit 1
read -r cmd a b
echo "$cmd $a $b" >> "$st/log"
case "$cmd" in
  set_default_active_thread_percentage) [ "${MPS_IGNORE:-0}" = 1 ] || echo "$a" > "$st/share" ;;
  get_default_active_thread_percentage) [ -e "$st/share" ] && echo "$(cat "$st/share").0" || echo "100.0" ;;
  set_default_device_pinned_mem_limit) [ "${MPS_IGNORE_MEM:-0}" = 1 ] || echo "$b" > "$st/mem$a" ;;
  get_default_device_pinned_mem_limit) cat "$st/mem$a" 2>/dev/null || echo "0M" ;;
  quit) rm -f "$st/running" ;;
esac
SH
chmod +x "${WORK}/bin/"*
export HM_NVIDIA_SMI="${WORK}/bin/nvidia-smi" HM_MPS_CONTROL="${WORK}/bin/mps" HM_DRI_DIR="${WORK}/dri-none"
export HM_MPS_PIPE_DIR="${WORK}/pipe" HM_MPS_LOG_DIR="${WORK}/mpslog"

run() { local lib="$1"; shift; rm -rf "${WORK}/st"; export MPS_STATE="${WORK}/st"
        ( . "${lib}"; "$@" ) > "${WORK}/out" 2> "${WORK}/err"; RC=$?; OUT="$(cat "${WORK}/out")"; }

suite() {
  local lib="$1"
  SMI_GPUS="0" run "${lib}" hm_gpu_throttle 30
  [ "${RC}" -eq 0 ] && [ "${OUT}" = "nvidia-mps 30" ] && [ "$(cat "${WORK}/st/share" 2>/dev/null)" = 30 ] \
    && ok "an NVIDIA GPU runs under MPS at the token's 30% share, read back from the daemon" || bad "nvidia 30%: rc=${RC} out=${OUT} err=$(cat "${WORK}/err")"
  SMI_GPUS="0 1" run "${lib}" hm_gpu_throttle 40 6144
  [ "${RC}" -eq 0 ] && [ "$(cat "${WORK}/st/mem0" 2>/dev/null)" = 6144M ] && [ "$(cat "${WORK}/st/mem1" 2>/dev/null)" = 6144M ] \
    && ok "the GPU memory budget is set and read back on every visible GPU" || bad "vram: rc=${RC} $(cat "${WORK}/err")"
  SMI_GPUS="0" MPS_IGNORE=1 run "${lib}" hm_gpu_throttle 30
  [ "${RC}" -ne 0 ] && [ "${OUT}" = none ] && grep -q 'did not take' "${WORK}/err" && [ ! -e "${WORK}/st/running" ] \
    && ok "a daemon that does not apply the share: the GPU is not used and MPS is stopped" || bad "ignored share: rc=${RC} out=${OUT}"
  SMI_GPUS="0" MPS_IGNORE_MEM=1 run "${lib}" hm_gpu_throttle 30 4096
  [ "${RC}" -ne 0 ] && [ "${OUT}" = none ] && grep -q 'memory budget' "${WORK}/err" && ok "a memory budget that does not take: the GPU is not used" || bad "ignored vram: rc=${RC}"
  SMI_GPUS="0" MPS_NO_START=1 run "${lib}" hm_gpu_throttle 30
  [ "${RC}" -ne 0 ] && [ "${OUT}" = none ] && ok "an MPS daemon that does not start: the GPU is not used" || bad "no start: rc=${RC}"
  SMI_GPUS="0" HM_MPS_CONTROL="${WORK}/bin/no-mps" run "${lib}" hm_gpu_throttle 30
  [ "${RC}" -ne 0 ] && grep -q 'cannot be enforced' "${WORK}/err" && ok "no MPS control binary: the GPU is not used" || bad "no mps binary: rc=${RC}"
  SMI_GPUS="" HM_DRI_DIR="${WORK}/dri" run "${lib}" hm_gpu_throttle 50
  [ "${RC}" -ne 0 ] && [ "${OUT}" = none ] && grep -q 'not NVIDIA' "${WORK}/err" && grep -q -- '--gpu-share 100' "${WORK}/err" \
    && ok "a non-NVIDIA GPU at a 50% grant is declined, naming --gpu-share 100" || bad "amd 50%: rc=${RC} out=${OUT}"
  SMI_GPUS="" HM_DRI_DIR="${WORK}/dri" run "${lib}" hm_gpu_throttle 100
  [ "${RC}" -eq 0 ] && [ "${OUT}" = whole ] && ok "a non-NVIDIA GPU at a 100% grant is used whole" || bad "amd 100%: rc=${RC} out=${OUT}"
  SMI_GPUS="" run "${lib}" hm_gpu_throttle 50
  [ "${RC}" -ne 0 ] && [ "${OUT}" = none ] && grep -q 'no GPU is visible' "${WORK}/err" && ok "no GPU in the container: none, saying how to pass one" || bad "no gpu: rc=${RC}"
  SMI_GPUS="0" run "${lib}" hm_gpu_throttle 0
  [ "${RC}" -ne 0 ] && ok "a 0% share is refused" || bad "0%: rc=${RC}"
  SMI_GPUS="0" run "${lib}" hm_gpu_throttle 30
  ( . "${lib}"; hm_gpu_client_env ) | grep "^CUDA_MPS_PIPE_DIRECTORY=${HM_MPS_PIPE_DIR}$" >/dev/null \
    && ok "the Ollama process gets the MPS pipe, so it is an MPS client" || bad "client env"
}

echo "== mesh-extension GPU throttle =="
suite "${LIB}"
echo "-- negative controls --"
control() {
  local label="$1" m="${WORK}/mut-${1}.sh"
  python3 - "${LIB}" "${m}" "$2" "$3" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src, encoding="utf-8").read()
if old not in s: sys.exit(1)
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
  local p0="${P}" f0="${F}"; suite "${m}" > "${WORK}/mut.out" 2>&1
  local reds; reds="$(grep -c '  FAIL ' "${WORK}/mut.out")"; P="${p0}"; F="${f0}"
  [ "${reds}" -gt 0 ] && ok "CONTROL ${label}: caught (${reds} red)" || bad "CONTROL ${label}: SURVIVED"
}
control no-readback 'if [ "${got%%.*}" != "${share}" ]; then' 'if false; then'
control non-nvidia-any-share '        if [ "${share}" -eq 100 ]; then echo whole; return 0; fi' '        echo whole; return 0'
control no-memory-check 'if [ "$(_hm_mps get_default_device_pinned_mem_limit "${d}" | tr -d '"' \\r'"' | head -1)" != "${vram}M" ]; then' 'if false; then'

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
