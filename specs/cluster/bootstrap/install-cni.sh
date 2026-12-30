#!/bin/bash
# install-cni.sh: put the Calico (Tigera) operator on a cluster that has no pod network yet.
#
# apps/01-calico.yaml delivers Calico through ArgoCD, but ArgoCD's own pods need a pod
# network to start, so on a fresh kubeadm cluster neither would ever come up. This applies
# the same operator version directly; the Application takes the same objects over later.
# Called by provision_calico (keys-provision), which then applies the Installation.
#
# Does nothing when the operator is there, or when a node is already Ready: that cluster has
# a network, and a second one on top would break it.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/etc/kubernetes/admin.conf}"

# Keep in step with targetRevision in apps/01-calico.yaml (tests/cluster/test-pi-bootstrap.sh).
CALICO_VERSION="v3.29.7"
CALICO_OPERATOR_SHA256="a571ef21476c026618a7c7b092a3ab1744ec191e02492655d8c1468ac08f25f2"
URL="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/tigera-operator.yaml"
WAIT="${HUGMESH_CRD_TIMEOUT:-120}"

wait_crd() {
    local end=$((SECONDS + WAIT))
    until kubectl wait --for=condition=established --timeout=30s crd/installations.operator.tigera.io >/dev/null 2>&1; do
        [ "${SECONDS}" -lt "${end}" ] || { echo "Calico: the operator's CRD was not ready within ${WAIT}s" >&2; return 1; }
        sleep 3
    done
}

if kubectl -n tigera-operator get deploy tigera-operator >/dev/null 2>&1; then
    echo "Calico operator already installed"
    wait_crd; exit
fi
# An unreadable node list is an error, not "no node is Ready".
ready="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')"
if grep -x True <<<"${ready}" >/dev/null; then
    echo "A node is already Ready: this cluster has a pod network, not installing Calico"
    exit 3
fi

tmp="$(mktemp)"; trap 'rm -f "${tmp}"' EXIT
echo "Installing the Calico operator (${CALICO_VERSION})"
curl -fsSL --retry 8 --retry-all-errors --retry-delay 5 --connect-timeout 20 -o "${tmp}" "${URL}"
echo "${CALICO_OPERATOR_SHA256}  ${tmp}" | sha256sum -c - >/dev/null 2>&1 \
    || { echo "Calico: ${URL} does not match its pinned checksum; not applied" >&2; exit 1; }
kubectl get namespace tigera-operator >/dev/null 2>&1 || kubectl create namespace tigera-operator
# Server-side: the Installation CRD is too large for the client-side apply annotation.
kubectl apply --server-side --force-conflicts -f "${tmp}" >/dev/null
wait_crd
