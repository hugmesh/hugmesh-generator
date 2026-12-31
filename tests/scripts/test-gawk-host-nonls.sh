#!/usr/bin/env bash
# test-gawk-host-nonls.sh — the ARM cross builders also turn gawk's NLS off on the BUILD HOST.
#
# Incident (2026-12-30): package.use/gawk (-nls) in every specs-*/portage fixed the TARGET
# sysroot, yet rpi-backend and jetson still lost sys-apps/gawk-5.4.2 in phase 1 with
# "gmsgfmt: found 1 fatal error" (tr.po). That build was --host=x86_64-pc-linux-gnu: the
# build-host copy, whose USE comes from the builder container's /etc/portage. The fix is
# pcs_seed_host_gawk_nonls, called by every non-x86 builder next to the other host seeds.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
P=0; F=0
ok()  { P=$((P+1)); printf '  PASS %s\n' "$1"; }
bad() { F=$((F+1)); printf '  FAIL %s\n' "$1" >&2; }
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT

# 1. EXECUTED: the function writes the exact USE line into the (overridden) host portage dir,
#    is idempotent, and never fails the build.
( PCS_HOST_PORTAGE_DIR="${TMP}/portage"
  export PCS_HOST_PORTAGE_DIR
  # shellcheck disable=SC1091
  source "${REPO}/scripts/_portage-config-lib.sh" >/dev/null 2>&1
  pcs_seed_host_gawk_nonls 2>/dev/null; rc1=$?
  pcs_seed_host_gawk_nonls 2>/dev/null; rc2=$?
  [ "${rc1}" -eq 0 ] && [ "${rc2}" -eq 0 ] ) && ok "function returns 0 twice" || bad "function failed or is not idempotent"
if [ "$(cat "${TMP}/portage/package.use/hugmesh-host-gawk" 2>/dev/null)" = "sys-apps/gawk -nls" ]; then
    ok "host package.use/hugmesh-host-gawk is exactly 'sys-apps/gawk -nls'"
else
    bad "host package.use/hugmesh-host-gawk missing or wrong"
fi

# 2. A failure to write must stay non-fatal (a build tool that aborts the run is worse).
( PCS_HOST_PORTAGE_DIR="/proc/nonexistent/portage"; export PCS_HOST_PORTAGE_DIR
  source "${REPO}/scripts/_portage-config-lib.sh" >/dev/null 2>&1
  pcs_seed_host_gawk_nonls 2>/dev/null ) && ok "unwritable dir is non-fatal" || bad "unwritable dir returned non-zero"

# 3. Every non-x86 builder calls it, inside the same root-gated seed block as the others.
n=0
for f in "${REPO}"/build-*-stage4.sh; do
    case "${f}" in *x86*) continue;; esac
    n=$((n+1)); b="$(basename "${f}")"
    if grep -q '^    pcs_seed_host_gawk_nonls$' "${f}" \
       && awk '/^if hostguard_mutation_allowed && \[ "\$\(id -u\)" -eq 0 \]; then$/{g=1} g&&/pcs_seed_host_gawk_nonls/{f=1} /^fi$/{g=0} END{exit !f}' "${f}"; then
        ok "${b} seeds host gawk -nls inside the guarded block"
    else
        bad "${b} does not call pcs_seed_host_gawk_nonls in the guarded seed block"
    fi
done
[ "${n}" -ge 9 ] && ok "checked ${n} ARM builders" || bad "only ${n} ARM builders found (want >= 9)"
printf '%s passed, %s failed\n' "${P}" "${F}"
[ "${F}" -eq 0 ]
