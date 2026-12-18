# shellcheck shell=bash
# gpu-throttle.sh — hold the extension node's GPU use to the share its token grants.
#
# A container gets WHOLE GPUs (docs/RESOURCE-LIMITS.md: "GPU is an allocation, not a
# throttle"). On NVIDIA, the Multi-Process Service makes a share enforceable: every CUDA
# client that connects through the MPS daemon is limited to a percentage of the GPU's
# streaming multiprocessors (set_default_active_thread_percentage) and to a pinned
# device-memory budget (set_default_device_pinned_mem_limit).
#
# ONE PATH TO THE GPU. The only GPU user on an extension node is the node's own Ollama,
# started with CUDA_MPS_PIPE_DIRECTORY so it is an MPS client. The NVIDIA device plugin is
# NOT installed on extension nodes, so no pod can claim nvidia.com/gpu there and bypass
# the throttle; agents and AI tasks reach the GPU through that Ollama endpoint.
#
# FAIL CLOSED. If the daemon does not start, or does not report back the share it was
# given, the GPU is not used (edge AI is turned off, saying why): an unthrottled model
# server on someone's desktop is the thing this exists to prevent. A GPU MPS cannot
# throttle (AMD, Intel) is used only when the token grants 100%; below that it is declined.
#
# Inputs (from extension_options.py render ... gpu-env): CUDA_MPS_ACTIVE_THREAD_PERCENTAGE,
# HUGMESH_GPU_VRAM_MIB (optional). Test seams: HM_NVIDIA_SMI, HM_MPS_CONTROL, HM_DRI_DIR.

HM_MPS_PIPE_DIR="${HM_MPS_PIPE_DIR:-/run/nvidia-mps}"
HM_MPS_LOG_DIR="${HM_MPS_LOG_DIR:-/run/nvidia-mps-log}"

_hm_gpu_note() { printf 'gpu-throttle: %s\n' "$*" >&2; }

# _hm_mps <command...>: one command to the MPS control daemon, its answer on stdout
_hm_mps() {
    printf '%s\n' "$*" | CUDA_MPS_PIPE_DIRECTORY="${HM_MPS_PIPE_DIR}" CUDA_MPS_LOG_DIRECTORY="${HM_MPS_LOG_DIR}" \
        "${HM_MPS_CONTROL:-nvidia-cuda-mps-control}" 2>/dev/null
}

# hm_gpu_throttle <share-percent> [vram-mib]
#   prints the GPU state on stdout, one of:
#     nvidia-mps <share>     the throttle is on and was read back
#     whole                  a non-NVIDIA GPU at a 100% grant
#     none                   no usable GPU (or it was declined); the reason is on stderr
#   and returns 0 when the GPU may be used, 1 when it must not be.
hm_gpu_throttle() {
    local share="${1:-}" vram="${2:-}" smi="${HM_NVIDIA_SMI:-nvidia-smi}"
    case "${share}" in ''|*[!0-9]*) _hm_gpu_note "no GPU share given"; echo none; return 1 ;; esac
    if [ "${share}" -lt 1 ] || [ "${share}" -gt 100 ]; then _hm_gpu_note "share ${share}% is outside 1..100"; echo none; return 1; fi
    local gpus
    gpus="$("${smi}" --query-gpu=index --format=csv,noheader 2>/dev/null | tr -d ' ' | grep -E '^[0-9]+$')"
    if [ -n "${gpus}" ]; then
        command -v "${HM_MPS_CONTROL:-nvidia-cuda-mps-control}" >/dev/null 2>&1 \
            || { _hm_gpu_note "nvidia-cuda-mps-control is missing: the GPU share cannot be enforced, so the GPU is not used"; echo none; return 1; }
        mkdir -p "${HM_MPS_PIPE_DIR}" "${HM_MPS_LOG_DIR}"
        CUDA_MPS_PIPE_DIRECTORY="${HM_MPS_PIPE_DIR}" CUDA_MPS_LOG_DIRECTORY="${HM_MPS_LOG_DIR}" \
            "${HM_MPS_CONTROL:-nvidia-cuda-mps-control}" -d >/dev/null 2>&1 \
            || { _hm_gpu_note "the MPS daemon did not start: the GPU is not used"; echo none; return 1; }
        _hm_mps set_default_active_thread_percentage "${share}" >/dev/null
        local got
        got="$(_hm_mps get_default_active_thread_percentage | tr -d ' \r' | head -1)"
        # MPS answers with a decimal (e.g. 30.0)
        if [ "${got%%.*}" != "${share}" ]; then
            _hm_gpu_note "MPS reports a ${got:-missing} share after ${share}% was set: the throttle did not take, so the GPU is not used"
            _hm_mps quit >/dev/null; echo none; return 1
        fi
        if [ -n "${vram}" ]; then
            local d
            for d in ${gpus}; do
                _hm_mps set_default_device_pinned_mem_limit "${d}" "${vram}M" >/dev/null
                if [ "$(_hm_mps get_default_device_pinned_mem_limit "${d}" | tr -d ' \r' | head -1)" != "${vram}M" ]; then
                    _hm_gpu_note "MPS did not take the ${vram} MiB memory budget on GPU ${d}: the GPU is not used"
                    _hm_mps quit >/dev/null; echo none; return 1
                fi
            done
        fi
        echo "nvidia-mps ${share}"; return 0
    fi
    if [ -d "${HM_DRI_DIR:-/dev/dri}" ] && ls "${HM_DRI_DIR:-/dev/dri}" 2>/dev/null | grep '^renderD' >/dev/null; then
        if [ "${share}" -eq 100 ]; then echo whole; return 0; fi
        _hm_gpu_note "this GPU is not NVIDIA, so a ${share}% share cannot be enforced (MPS is NVIDIA only); it is not used. Mint the token with --gpu-share 100 to give it the whole GPU"
        echo none; return 1
    fi
    _hm_gpu_note "no GPU is visible in the container (was it started with --gpus / --device /dev/dri?)"
    echo none; return 1
}

# hm_gpu_stop: stop the MPS daemon if this node started one (no GPU user is left)
hm_gpu_stop() { _hm_mps quit >/dev/null 2>&1 || true; }

# hm_gpu_client_env: what an MPS client (the node's Ollama) needs in its environment
hm_gpu_client_env() {
    printf 'CUDA_MPS_PIPE_DIRECTORY=%s\nCUDA_MPS_LOG_DIRECTORY=%s\n' "${HM_MPS_PIPE_DIR}" "${HM_MPS_LOG_DIR}"
}
