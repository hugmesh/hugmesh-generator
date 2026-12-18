#!/usr/bin/env bash
# extension-pool.sh — add mesh-extension nodes (joined desktops, edge devices) to the AI
# stack's pools, or take them out. For devops and admins; the admin console does the same
# through admin-bff. See docs/MESH-EXTENSION.md, section 3.
#
#   scripts/extension-pool.sh list
#   scripts/extension-pool.sh add    <node> agent-gpu            the agents' GPU pool
#   scripts/extension-pool.sh add    <node> ai-task:<task>       an AI task's workloads
#   scripts/extension-pool.sh remove <node> agent-gpu | ai-task:<task>
#
# Uses your own kubeconfig: you need the hugmesh-extension-pools ClusterRole
# (specs/cluster/manifests/edge-ai/extension-pools-rbac.yaml). Pool labels live under
# node-restriction.kubernetes.io/, which a kubelet cannot set on itself, so only this
# operation puts a node in a pool.
set -euo pipefail
KUBECTL="${KUBECTL:-kubectl}"
NS="hugmesh-inference"
PREFIX="node-restriction.kubernetes.io"
#: the AI tasks a node can join; each task's Deployment carries the matching affinity term
#: (tests/scripts/test-mesh-extension-pool.sh checks the two agree)
AI_TASKS=(edge-ai-analysis edge-ai-tts)

die() { echo "extension-pool: $*" >&2; exit 1; }
usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

pool_label() { # <pool> -> the node label key, or exit
    case "$1" in
        agent-gpu) echo "${PREFIX}/hugmesh-pool-agent-gpu" ;;
        ai-task:*)
            local t="${1#ai-task:}" known
            for known in "${AI_TASKS[@]}"; do [ "${t}" = "${known}" ] && { echo "${PREFIX}/hugmesh-ai-task-${t}"; return; }; done
            die "'${t}' is not an AI task a node can join (known: ${AI_TASKS[*]})" ;;
        *) die "unknown pool '$1' (agent-gpu, or ai-task:<task>)" ;;
    esac
}

node_label() { # <node> <key> -> value or "" (the labels as JSON: an exact key lookup, no jsonpath escaping)
    "${KUBECTL}" get node "$1" -o json 2>/dev/null \
        | python3 -c 'import json,sys; print(((json.load(sys.stdin).get("metadata") or {}).get("labels") or {}).get(sys.argv[1], ""))' "$2" 2>/dev/null || true
}

can() { [ "$("${KUBECTL}" auth can-i "$@" 2>/dev/null)" = yes ]; }

cmd="${1:-}"
case "${cmd}" in
    list)
        exec "${KUBECTL}" get nodes -l hugmesh.net/extension=true -L hugmesh.net/extension-admin,hugmesh.net/edge-ai,hugmesh.net/gpu-share \
            -L "${PREFIX}/hugmesh-pool-agent-gpu" $(for t in "${AI_TASKS[@]}"; do printf -- '-L %s/hugmesh-ai-task-%s ' "${PREFIX}" "${t}"; done) ;;
    add|remove) [ "$#" -eq 3 ] || usage ;;
    *) usage ;;
esac
node="$2"; pool="$3"
key="$(pool_label "${pool}")"
can patch nodes || die "you may not change node labels (bind the hugmesh-extension-pools ClusterRole to yourself)"
"${KUBECTL}" get node "${node}" >/dev/null 2>&1 || die "no node named ${node}"
[ "$(node_label "${node}" hugmesh.net/extension)" = true ] \
    || die "${node} is not a mesh-extension node; pools are for extension nodes only"

if [ "${cmd}" = add ]; then
    if [ "${pool}" = agent-gpu ] && [ "$(node_label "${node}" hugmesh.net/edge-ai)" != true ]; then
        die "${node} has no edge AI (its token was minted without --edge-ai, or its desktop turned the GPU off); it cannot serve the agents' GPU pool"
    fi
    "${KUBECTL}" label node "${node}" "${key}=true" --overwrite >/dev/null
    echo "${node} is in ${pool}"
    exit 0
fi

"${KUBECTL}" label node "${node}" "${key}-" >/dev/null
if [ "${pool}" != agent-gpu ]; then
    # the scheduler does not move running pods when a node leaves a pool
    # (requiredDuringScheduling...IgnoredDuringExecution): remove the task's pods there
    can delete pods -n "${NS}" || die "the label is removed, but you may not delete the task's pods still on ${node}"
    "${KUBECTL}" -n "${NS}" delete pod -l "app=hugmesh-${pool#ai-task:}" --field-selector "spec.nodeName=${node}" >/dev/null
fi
echo "${node} left ${pool}"
