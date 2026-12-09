#!/usr/bin/env bash
# test-kind-argocd-git-timeouts.sh — the kind bootstrap must give ArgoCD headroom for the FIRST
# clone of the GitOps repo, offline.
#
# WHY. The repo-server kills `git fetch` at ARGOCD_EXEC_TIMEOUT (default 90s) and DELETES the partial
# pack, so on a slow egress path (a VPN tunnel) every attempt restarts from zero. Every git-path
# Application then sits in "DeadlineExceeded", vault-0 is never created and `make kind-up` dies at
# "vault-0 never reached Running" (measured 2026-12-09, a 77MB pack never finishing inside 90s).
#
# TRAP THIS ALSO PINS. ARGOCD_GIT_REQUEST_TIMEOUT and the controller's REPO_SERVER_TIMEOUT_SECONDS are
# wired to argocd-cmd-params-cm by the install manifest; a plain `set env` of them makes the next
# server-side apply fail ("valueFrom: Invalid value: may not be specified when value is not empty").
# So those two go through the ConfigMap, and only ARGOCD_EXEC_TIMEOUT (not in the manifest) is an env var.
#
# Offline: bash + grep + awk. It reads the script; the live proof is `make kind-up` on a cold cluster.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOOT="$(cd "${HERE}/../.." && pwd)/specs/cluster/bootstrap/kind-local/bootstrap-kind.sh"
pass=0; fail=0
ok()  { echo "  PASS $*"; pass=$((pass+1)); }
bad() { echo "  FAIL $*"; fail=$((fail+1)); }
has() { grep -Eq -- "$1" "${BOOT}"; }

has 'controller\.repo\.server\.timeout\.seconds' && ok "controller repo-server timeout goes through the ConfigMap" \
  || bad "controller.repo.server.timeout.seconds is not set in argocd-cmd-params-cm"
has 'reposerver\.git\.request\.timeout' && ok "git request timeout goes through the ConfigMap" \
  || bad "reposerver.git.request.timeout is not set in argocd-cmd-params-cm"
has 'set env deploy/argocd-repo-server "ARGOCD_EXEC_TIMEOUT=' && ok "ARGOCD_EXEC_TIMEOUT is set on the repo-server" \
  || bad "ARGOCD_EXEC_TIMEOUT is not set on the repo-server (git fetch dies at 90s)"
# The two cm-wired vars must NOT be set as plain env (clashes with the next server-side apply).
if grep -Eq 'set env .*(ARGOCD_GIT_REQUEST_TIMEOUT|ARGOCD_APPLICATION_CONTROLLER_REPO_SERVER_TIMEOUT_SECONDS)=' "${BOOT}"; then
  bad "a cm-wired ArgoCD timeout is set with 'set env' (clashes with the manifest's configMapKeyRef)"
else ok "no cm-wired timeout is set as a plain env var"; fi
# Order: raised BEFORE the apps are applied (the first fetch happens when the first app lands).
t=$(grep -n 'argocd-cmd-params-cm' "${BOOT}" | head -1 | cut -d: -f1)
a=$(grep -n '^log "Waiting for ArgoCD to be ready"' "${BOOT}" | head -1 | cut -d: -f1)
{ [ -n "${t}" ] && [ -n "${a}" ] && [ "${t}" -lt "${a}" ]; } && ok "timeouts are raised before ArgoCD is waited on and apps applied" \
  || bad "timeouts are not raised before the wait for ArgoCD"
echo "test-kind-argocd-git-timeouts: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
