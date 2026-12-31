#!/usr/bin/env bash
# seal-mesh-extension-keys.sh — seal a mesh-extension KEYS folder for the Docker
# extension node (clients/docker-mesh-extension).
#
#   scripts/gen-provision-keys.sh -r mesh-extension -o keys-ext
#   scripts/seal-mesh-extension-keys.sh keys-ext sealed-ext <ca.crt> <ca.key> <node-name> [options]
#
# options (chosen now, carried inside the sealed bundle; the desktop can only lower them):
#   --edge-ai  [--edge-ai-models a,b] [--edge-ai-model-default m]   run Ollama on this node
#   --gpu none|all|0,1   --gpu-share PCT (default 50)   --gpu-vram MIB   the GPU and its throttle
#   --cpus N   --memory SIZE   --ollama-parallel N   --ollama-max-models N
#   --join DIR   the join details `sudo hugmesh-extension-keys DIR` collected on the
#                control-plane node; without it, fill them into keys-ext by hand
#
# writes sealed-ext/keys.hmkeys (the encrypted folder) and sealed-ext/unlock.pem (the
# only key that opens it, mode 0600). Hand the two over SEPARATELY: the bundle can go
# anywhere, the unlock key goes to the machine as a Docker secret. Then delete the
# plain keys-ext folder. See clients/docker-mesh-extension/README.md.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../clients/docker-mesh-extension/lib/keys-bundle.sh
. "${HERE}/../clients/docker-mesh-extension/lib/keys-bundle.sh"

if [ "$#" -lt 5 ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    [ "$#" -ge 5 ] || exit 2
    exit 0
fi
command -v openssl >/dev/null 2>&1 || { echo "seal-mesh-extension-keys: openssl is required" >&2; exit 2; }

JOIN="" ARGS=()
while [ "$#" -gt 0 ]; do
    if [ "$1" = --join ]; then
        [ "$#" -ge 2 ] || { echo "seal-mesh-extension-keys: --join needs a folder" >&2; exit 2; }
        JOIN="$2"; shift 2
    else ARGS+=("$1"); shift; fi
done
set -- "${ARGS[@]}"
[ "$#" -ge 5 ] || { echo "seal-mesh-extension-keys: five arguments are needed before the options" >&2; exit 2; }
OUT="$2"
if [ -n "${JOIN}" ]; then
    # Filled into a private copy: the KEYS folder itself stays as it was.
    STAGE="$(umask 077 && mktemp -d)"; trap 'rm -rf "${STAGE}"' EXIT
    (umask 077 && cp -R "$1" "${STAGE}/keys")
    hm_fill_join "${JOIN}" "${STAGE}/keys"
    shift; set -- "${STAGE}/keys" "$@"
fi
hm_seal_keys "$@"
echo "sealed: ${OUT}/keys.hmkeys"
echo "unlock key: ${OUT}/unlock.pem  (deliver it separately; never next to the bundle)"
