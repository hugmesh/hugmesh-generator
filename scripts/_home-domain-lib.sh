#!/usr/bin/env bash
# _home-domain-lib.sh — SOURCED helper: the one domain home and building management is
# switched on for (hugmesh-generator#1643). ONE implementation, sourced by the two
# stage4 builders whose build gate offers the `home` service (x86, rpi5; the buildGate
# of the `home` slug in specs/cluster/optional-services.yaml).
#
#   --home-domain <domain>
#
# A mesh runs one Home Assistant, so the building app belongs to one domain: the home
# BFF answers on that domain's addresses (the domain and every name under it) and
# refuses requests that arrived at any other (hugmesh-home-bff-api, HostDomain).
#
# THE HAND-OFF. home_domain_render writes ONE JSON-6902 patch into the BAKED
# apps/39c-home-bff-api.yaml (which ArgoCD reads from the image) that fills the
# git-empty home-bff-host-domain ConfigMap with `domain: <domain>`. The home BFF reads
# it as HOME_HOST_DOMAIN and stores it once, at its first start; after that a SUPERADMIN
# changes it in the admin console, and a later start never overwrites that.
#
# Checked here, at second 0: a lowercase DNS name of two labels or more, given once.
# home_domain_check (after the role is final) refuses the flag when the `home` service
# is not selected, and drops it with a warning on a CLIENT role (no cluster tree).
# Refused at bake, before anything is written: a baked tree with no
# apps/39c-home-bff-api.yaml, or one that no longer carries exactly one `      patches:`
# line.
#
# CONTRACT FOR CALLERS (all of it lives in the builder):
#   * define err() and warn() — this file calls err and then `exit 1`;
#   * call home_domain_add "${2:-}" from the argument loop;
#   * call home_domain_check once ROLE_CLIENT is final and OPTIONAL_SERVICES settled
#     (it reads _opt_selected from scripts/_optional-services-lib.sh);
#   * print home_domain_plan_line inside the --print-plan block;
#   * call home_domain_render "${SYSROOT}/var/lib/hugmesh/cluster" after rebrand_sysroot.
#
# With no flag nothing is touched, so the image is byte-identical to one built without
# it. Nothing here runs err/exit inside a subshell, and nothing uses `local a=$1 b=$a`.

# The domain, or "" when the flag was not given.
HOME_DOMAIN_NAME=""

# home_domain_add VALUE — parse and check the --home-domain argument.
home_domain_add() {
    local name
    name="${1:-}"
    if [ -z "${name}" ]; then
        err "--home-domain needs a value: the domain home and building management is for, such as shop.example"; exit 1
    fi
    if [ -n "${HOME_DOMAIN_NAME}" ]; then
        err "--home-domain is given twice (${HOME_DOMAIN_NAME} and ${name}): a mesh runs one Home Assistant, so the building app belongs to one domain"; exit 1
    fi
    if [ "${#name}" -gt 253 ] || ! [[ "${name}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
        err "--home-domain '${name}' is not a domain name (allowed: a lowercase RFC-1123 dotted name such as shop.example, with no scheme, port or path)"; exit 1
    fi
    HOME_DOMAIN_NAME="${name}"
}

# home_domain_check — after the role and the service selection are final.
home_domain_check() {
    [ -n "${HOME_DOMAIN_NAME}" ] || return 0
    if ${ROLE_CLIENT:-false}; then
        warn "--home-domain ${HOME_DOMAIN_NAME} on CLIENT role '${ROLE:-}' — dropped: home and building management is a k8s NODE service (no cluster tree on a desktop)."
        HOME_DOMAIN_NAME=""
        return 0
    fi
    if ! _opt_selected home; then
        err "--home-domain ${HOME_DOMAIN_NAME}: the home service is not selected for this build; add 'home' to --optional-services (or use --all-services)"; exit 1
    fi
    return 0
}

# home_domain_plan_line — the --print-plan line; NOTHING without the flag.
home_domain_plan_line() {
    if [ -n "${HOME_DOMAIN_NAME}" ]; then printf 'PLAN_HOME_DOMAIN=%s\n' "${HOME_DOMAIN_NAME}"; fi
    return 0
}

# home_domain_render TREE — the patch into TREE/apps/39c-home-bff-api.yaml.
# TREE is the BAKED cluster tree. No flag: nothing is touched. No tree: nothing either.
# Any refusal writes nothing and exits 1.
home_domain_render() {
    local tree app tmp
    tree="${1:?home_domain_render needs the baked cluster tree}"
    app="${tree}/apps/39c-home-bff-api.yaml"
    [ -n "${HOME_DOMAIN_NAME}" ] || return 0
    [ -d "${tree}" ] || return 0
    if [ ! -f "${app}" ]; then
        err "--home-domain: the baked tree has no apps/39c-home-bff-api.yaml (is the home service pruned?), so the domain cannot reach the home BFF"; exit 1
    fi
    if [ "$(grep -cE '^      patches:$' "${app}")" != 1 ]; then
        err "--home-domain: apps/39c-home-bff-api.yaml no longer carries exactly one '      patches:' line; refusing to guess where the home domain goes"; exit 1
    fi
    tmp="$(mktemp)"
    {
        echo "        # Written by the builder from --home-domain (#1643): the domain the building"
        echo "        # app belongs to (manifests/home-bff-api/host-domain.yaml)."
        echo "        - target: { version: v1, kind: ConfigMap, name: home-bff-host-domain }"
        echo "          patch: |-"
        # The name was checked to be a DNS name: nothing in it a double-quoted YAML scalar reads.
        printf '            - { op: add, path: /data, value: { domain: "%s" } }\n' "${HOME_DOMAIN_NAME}"
    } > "${tmp}"
    awk -v f="${tmp}" '
        { print }
        /^      patches:$/ { while ((getline l < f) > 0) print l }' "${app}" > "${app}.new" && mv "${app}.new" "${app}"
    rm -f "${tmp}"
    if declare -F info >/dev/null 2>&1; then
        info "Home and building management is for ${HOME_DOMAIN_NAME} (the home BFF's host-domain)"
    fi
    return 0
}
