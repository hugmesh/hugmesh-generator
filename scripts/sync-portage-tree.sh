#!/usr/bin/env bash
# sync-portage-tree.sh — refresh the Gentoo tree the builders use, so a newly generated image is
# built against the CURRENT tree (latest kernel, toolchain, packages), not the snapshot frozen
# when the builder image was built (Dockerfile.build runs emerge-webrsync ONCE, at image-build
# time: a build 65 days later still resolved against that 65-day-old tree).
#
# Every builder bind-mounts this container's /var/db/repos/gentoo into its sysroot and only runs
# emerge-webrsync when the tree is ABSENT, so the refresh has to happen here, before the builder.
#
# Runs ONLY inside a disposable builder container (hostguard_mutation_allowed) and as root: it
# never touches a developer's real host tree. NEVER fatal: an offline or failed sync warns with
# the tree's age and the build proceeds on what it has.
#   HUGMESH_PORTAGE_SYNC=0           skip (offline / reproducible rebuild against the same tree)
#   HUGMESH_PORTAGE_MAX_AGE_H=<n>    skip when the tree was synced within n hours (default 0 = sync on
#                                    EVERY image, so each one starts from the newest tree)
#   HUGMESH_SYNC_IN_CHROOT=1         set by pcs_sync_portage_tree when it runs this INSIDE the image
#                                    chroot (the caller already passed hostguard_mutation_allowed;
#                                    the chroot has no docker marker of its own)
#   HUGMESH_PORTAGE_TREE=<dir>       tree location (default /var/db/repos/gentoo; tests override)
set -u
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_host-guard-lib.sh"
TREE="${HUGMESH_PORTAGE_TREE:-/var/db/repos/gentoo}"
MAX_H="${HUGMESH_PORTAGE_MAX_AGE_H:-0}"
say() { echo "[portage-sync] $*" >&2; }

[ "${HUGMESH_PORTAGE_SYNC:-1}" = 0 ] && { say "HUGMESH_PORTAGE_SYNC=0 — keeping the tree as is"; exit 0; }
# shellcheck source=scripts/_host-guard-lib.sh
if [ -z "${HUGMESH_PORTAGE_TREE:-}" ] && [ "${HUGMESH_SYNC_IN_CHROOT:-0}" != 1 ]; then
    [ -f "${LIB}" ] && . "${LIB}" || { say "host-guard lib missing — not syncing"; exit 0; }
    hostguard_mutation_allowed || { say "not inside a builder container — leaving the host tree alone"; exit 0; }
    [ "$(id -u)" -eq 0 ] || { say "not root — cannot sync"; exit 0; }
fi

# age of the tree in whole hours: metadata/timestamp.chk (portage's own sync stamp), else mtime.
stamp_epoch() {
    local f="${TREE}/metadata/timestamp.chk" e
    if [ -r "${f}" ] && e="$(date -u -d "$(cat "${f}")" +%s 2>/dev/null)"; then echo "${e}"; return; fi
    stat -c %Y "${TREE}/metadata" 2>/dev/null || echo 0
}
age_h() { local s; s="$(stamp_epoch)"; [ "${s}" -gt 0 ] && echo $(( ($(date +%s) - s) / 3600 )) || echo -1; }

before="$(age_h)"
if [ "${before}" -ge 0 ] && [ "${before}" -lt "${MAX_H}" ]; then
    say "tree is ${before}h old (< ${MAX_H}h) — fresh enough"; exit 0
fi
say "tree is $([ "${before}" -ge 0 ] && echo "${before}h" || echo unknown) old — refreshing (emerge-webrsync, then emaint sync as fallback)"
# --quiet keeps the Studio log readable; the age line after it is the evidence.
if timeout 1800 emerge-webrsync --quiet >/dev/null 2>&1 || timeout 1800 emaint sync -r gentoo >/dev/null 2>&1; then
    say "synced: tree is now $(age_h)h old"
else
    say "WARNING: sync failed (offline?) — building against the existing tree, $([ "${before}" -ge 0 ] && echo "${before}h" || echo "of unknown age") old; latest packages/kernel will NOT be picked up"
fi
exit 0
