#!/usr/bin/env bash
# _node-report-bake-lib.sh — SOURCED helper: bake the two node REPORT helpers into an
# image sysroot. ONE definition, every builder.
#
# THE GAP THIS CLOSES.
# Both helpers shipped in specs/ only and were baked into ZERO images:
#   * hugmesh-device-enrollment-report — the one-shot liveness self-report that
#     provision_device_registry() runs on a registry-enrolled node (admin-bff #68). Every
#     first boot logged "hugmesh-device-enrollment-report missing from image".
#   * hugmesh-node-report-token — the node's own narrow ROLE_NODE_REPORT bearer token
#     (#748, admin-bff #232/#269). The enrollment report, hugmesh-tor-export-sync and the
#     network link report (#1575) all ask it for a token and quietly fall back to the
#     legacy credential when it is not there, so on a real node the per-device credential
#     that provision_node_report_credential() installs was never used.
#
# WHY A LIB (the same reason as _node-storage-bake-lib.sh). With one function the bake
# is a thing that can be EXECUTED: tests/scripts/test-node-report-bake.sh sources this
# file, runs bake_node_report against a sandbox sysroot and asserts both files landed at
# those paths with those modes, then proves every build-*-stage4.sh reaches the call on a
# mesh node (bash's own parser, not a grep), and runs provision.sh's first boot against
# the baked sysroot. Effect, not presence.
#
# Callers: every build-*-stage4.sh, unconditionally on any image that joins the mesh.
# Both helpers are INERT by CONTENT: without node.env the self-report exits 0, and
# without the three NODE_REPORT_* keys the token helper prints nothing and exits 1 (the
# callers then keep their legacy credential). The only legitimate gate is the x86
# builder's `! ${UNAFFILIATED}` (a plain desktop has no mesh at all).

# bake_node_report <SYSROOT> <SHARED_SPECS>
#
# Installs both helpers into <SYSROOT>/usr/sbin (0755) and creates the self-report's
# marker directory. Returns 0 on success; on a missing source spec it prints the
# offending path and returns 1.
bake_node_report() {
    local sysroot="${1:-}" specs="${2:-}"
    if [ -z "${sysroot}" ] || [ -z "${specs}" ]; then
        printf 'bake_node_report: usage: bake_node_report <SYSROOT> <SHARED_SPECS>\n' >&2
        return 1
    fi

    # (src-relative-to-specs, dest-relative-to-sysroot, mode) — both are EXECUTED.
    local -a spec_map=(
        "usr/sbin/hugmesh-device-enrollment-report|usr/sbin/hugmesh-device-enrollment-report|0755"
        "usr/sbin/hugmesh-node-report-token|usr/sbin/hugmesh-node-report-token|0755"
    )

    local entry src dst mode rc=0
    for entry in "${spec_map[@]}"; do
        src="${specs}/${entry%%|*}"
        dst="${entry#*|}"; mode="${dst#*|}"; dst="${sysroot}/${dst%%|*}"
        if [ ! -r "${src}" ]; then
            printf 'bake_node_report: missing spec source: %s\n' "${src}" >&2
            rc=1; continue
        fi
        mkdir -p "$(dirname "${dst}")" || { rc=1; continue; }
        install -m "${mode}" "${src}" "${dst}" || { rc=1; continue; }
    done

    # THE CRON PATH. Every caller runs the token helper by its bare name
    # (`hugmesh-node-report-token`), and two of them run from /etc/cron.d, where cronie's
    # default PATH is /usr/bin:/bin. On a split /usr/sbin the helper in /usr/sbin is then
    # never found and every report quietly keeps the legacy credential. So the name is
    # also put on /usr/bin, as a symlink to the one real file. Where /usr/sbin and
    # /usr/bin are already the same directory (a merged-usr root), the helper is on that
    # PATH as it is, and a link there would replace the real file with a loop to itself:
    # no link then.
    if [ "${rc}" -eq 0 ]; then
        local sb bn
        sb="$(cd "${sysroot}/usr/sbin" 2>/dev/null && pwd -P)" || sb=""
        mkdir -p "${sysroot}/usr/bin" || rc=1
        bn="$(cd "${sysroot}/usr/bin" 2>/dev/null && pwd -P)" || bn=""
        if [ -n "${sb}" ] && [ -n "${bn}" ] && [ "${sb}" != "${bn}" ]; then
            ln -sfn ../sbin/hugmesh-node-report-token "${sysroot}/usr/bin/hugmesh-node-report-token" || rc=1
        fi
    fi

    # The self-report's one-shot marker lives here (the device-registry cache dir the
    # Layer-B bake also creates; created again so this bake stands on its own).
    mkdir -p "${sysroot}/var/lib/hugmesh/device-registry" || rc=1

    [ "${rc}" -eq 0 ] || printf 'bake_node_report: node report bake FAILED for sysroot %s\n' "${sysroot}" >&2
    return "${rc}"
}
