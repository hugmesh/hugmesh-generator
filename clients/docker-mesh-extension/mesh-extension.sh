#!/usr/bin/env bash
# mesh-extension.sh — start, watch or stop this desktop's HugMesh mesh-extension node.
#
#   mesh-extension.sh --bundle keys.hmkeys --unlock unlock.pem [--image IMG]
#   mesh-extension.sh --logs | --status | --stop
#
# The token's limits come from extension.public.json next to the bundle, lowered by this
# desktop's own limits (HUGMESH_CPUS, HUGMESH_BUILD_MEMORY, HUGMESH_GPUS; see
# docs/RESOURCE-LIMITS.md), never raised. The node re-checks its real limits against the
# sealed copy and refuses to start above them. Watch `--logs` for the admin login code.
# See docs/MESH-EXTENSION.md.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAME="hugmesh-mesh-extension"
IMAGE="hugmesh/mesh-extension:latest"
DOCKER="${HM_DOCKER:-docker}"
BUNDLE=""; UNLOCK=""; ACTION="start"
usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle) BUNDLE="$2"; shift ;;
        --unlock) UNLOCK="$2"; shift ;;
        --image) IMAGE="$2"; shift ;;
        --logs) ACTION=logs ;;
        --status) ACTION=status ;;
        --stop) ACTION=stop ;;
        -h|--help) usage 0 ;;
        *) echo "mesh-extension: unknown option $1" >&2; usage ;;
    esac
    shift
done

case "${ACTION}" in
    logs) exec "${DOCKER}" logs -f "${NAME}" ;;
    status) exec "${DOCKER}" ps -a --filter "name=^${NAME}$" --format '{{.Names}}  {{.Status}}' ;;
    stop) "${DOCKER}" rm -f "${NAME}" >/dev/null && echo "stopped; the encrypted state volume is kept (docker volume rm hugmesh-ext-state to forget this node)"; exit 0 ;;
esac

[ -f "${BUNDLE}" ] || { echo "mesh-extension: --bundle names no file" >&2; exit 2; }
[ -f "${UNLOCK}" ] || { echo "mesh-extension: --unlock names no file (the unlock key is delivered separately from the bundle)" >&2; exit 2; }
PUB="$(dirname "${BUNDLE}")/extension.public.json"
[ -f "${PUB}" ] || { echo "mesh-extension: no extension.public.json next to the bundle (it is written when the token is sealed)" >&2; exit 2; }
if [ "$(uname -s)" = Linux ] && [ -n "$(find "${UNLOCK}" -perm /077 2>/dev/null)" ]; then
    echo "mesh-extension: ${UNLOCK} is readable by others; chmod 600 it first" >&2; exit 2
fi
command -v python3 >/dev/null 2>&1 || { echo "mesh-extension: python3 is needed to read the token's limits" >&2; exit 2; }
read -r -a LIMITS <<<"$(python3 "${HERE}/lib/extension_options.py" render "${PUB}" docker)" \
    || { echo "mesh-extension: the token's options are not valid" >&2; exit 2; }
# docker's quoted GPU list ("device=0,1") arrives as one word with its quotes
NODE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["node"])' "${PUB}")"

"${DOCKER}" run -d --name "${NAME}" --hostname "${NODE}" --restart unless-stopped \
    --privileged --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
    --tmpfs /run:rw,nosuid,nodev,mode=0755 --tmpfs /tmp \
    -v /lib/modules:/lib/modules:ro \
    -v hugmesh-ext-state:/var/lib/hugmesh-state -v hugmesh-ext-containerd:/var/lib/containerd \
    -v hugmesh-ext-ollama:/var/lib/hugmesh-ollama \
    -v "$(cd "$(dirname "${BUNDLE}")" && pwd)/$(basename "${BUNDLE}"):/bundle/keys.hmkeys:ro" \
    -v "$(cd "$(dirname "${UNLOCK}")" && pwd)/$(basename "${UNLOCK}"):/run/secrets/hugmesh_unlock:ro" \
    ${LIMITS[@]+"${LIMITS[@]}"} "${IMAGE}" >/dev/null
echo "started ${NODE}. An admin must approve it: run '$0 --logs' for the login code."
