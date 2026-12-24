#!/usr/bin/env bash
# _domain-idp-lib.sh — SOURCED helper: the per-domain identity-provider choice
# (issue #47, Domain.idp) for the image CLI. ONE implementation, sourced by every
# stage4 builder (build-*-stage4.sh), so the ten parsers cannot drift apart.
#
#   --domain-idp <domain>=own|superdomain      (repeatable)
#
# The Studio already models this choice as Domain.idp (core/config.py,
# DOMAIN_IDP_CHOICES = superdomain|own, default superdomain) and writes it into the
# mesh manifest's domains[] with the default OMITTED, so a manifest with no `own`
# domain keeps its pre-#47 bytes. A stage4 builder does not write that manifest (the
# Studio session does), so the image-side record is a baked file with the same field
# name, the same two values and the same omit-the-default rule:
#
#   /etc/hugmesh/domain-idp      one `<domain>=own` line per own-Casdoor domain
#
# The file exists ONLY when at least one domain is `own`. `superdomain` is accepted
# (it is the explicit spelling of the default) and records nothing, so an image built
# with no flag, or with only `=superdomain` flags, is byte-identical to one built
# before this flag existed.
#
# THE BUILD-TIME ELEMENT WRITER (#266, operator choice 2026-12-22: the build flag is the
# input channel, replacing the first-boot read of decision 42(b)). domain_idp_render_appset
# writes one element per own domain into the BAKED apps/05b-casdoor-domains.yaml, which
# ArgoCD reads from the image (the git copy keeps `elements: []` forever: a committed row
# would stand up a Casdoor on every tracking cluster). Each element's fields:
#
#   slug            the domain's brand id: `<domain>=own:<id>` when given, else the
#                   Studio's default_brand_id(name) ("acme.example" -> "acme-example")
#   casdoorOrg      = slug    (decision 29a)
#   nsPrefix        = slug    (decision 29a; the instance lands in <slug>-pki)
#   clusterDomain   the domain name
#   selinuxLevel    MCS pair, admin-bff McsCategoryAllocator's rule (decision 29c):
#   selinuxLevelPg  slot n = (s0:c<256+2n>, s0:c<257+2n>), n = the own domain's
#                   0-based position in the flags, at most 384 domains
#   idp             own
#
# Refused at bake, before anything is written: a slug two domains share, a slug the
# platform's own namespaces use, a slug too long for <slug>-pki, more domains than the
# range holds, and a baked 05b that is missing or no longer carries `elements: []`.
#
# CONTRACT FOR CALLERS (all of it lives in the builder):
#   * define err() — this file calls it and then `exit 1`, like the builders' own
#     _validate_* helpers do;
#   * call domain_idp_add "${2:-}" from the argument loop;
#   * after the loop, once CLUSTER_DOMAIN and (where the builder has it) DOMAINS are
#     final, call domain_idp_check "${CLUSTER_DOMAIN}" "${DOMAINS:-}";
#   * print domain_idp_plan_line inside the --print-plan block;
#   * call domain_idp_bake "${SYSROOT}/etc/hugmesh" where the sysroot's /etc/hugmesh
#     is being written.
#
# Nothing here forks a subshell that could swallow an `exit`, and nothing uses
# `local a=$1 b=$a` (bash 5.3 localises every name before assigning it).

# The closed vocabulary. tests/scripts/test-domain-idp-flag.sh pins this against
# DOMAIN_IDP_CHOICES in studio/hugmesh_studio/core/config.py.
DOMAIN_IDP_SUPERDOMAIN="superdomain"
DOMAIN_IDP_OWN="own"

# Newline-separated "<domain>=<idp>" records, in the order given. A string rather
# than an array: an empty array is "unbound" under `set -u` on older bash.
DOMAIN_IDP_SPECS=""

# domain_idp_add VALUE — parse and record one --domain-idp argument.
domain_idp_add() {
    local spec name idp
    spec="${1:-}"
    if [ -z "${spec}" ]; then
        err "--domain-idp needs a value: <domain>=own|superdomain"; exit 1
    fi
    case "${spec}" in
        *=*) ;;
        *) err "--domain-idp '${spec}' has no '=': expected <domain>=own|superdomain"; exit 1 ;;
    esac
    name="${spec%%=*}"
    idp="${spec#*=}"
    # Lowercase RFC-1123 dotted name — the same shape every builder demands of
    # --domains elements, because the name is later written into root-read files.
    if ! [[ "${name}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
        err "--domain-idp domain '${name}' is not a valid DNS name (allowed: lowercase RFC-1123 dotted name)"; exit 1
    fi
    case "${idp}" in
        "${DOMAIN_IDP_SUPERDOMAIN}"|"${DOMAIN_IDP_OWN}") ;;
        "${DOMAIN_IDP_OWN}:"*)
            # own:<id> — the domain's brand id when it is not the default one
            if ! [[ "${idp#*:}" =~ ^[a-z0-9]([a-z0-9-]{0,57}[a-z0-9])?$ ]]; then
                err "--domain-idp '${spec}': the id after own: must be a lowercase DNS label of at most 59 characters (it names the <id>-pki namespace)"; exit 1
            fi ;;
        *) err "--domain-idp '${spec}': idp must be ${DOMAIN_IDP_OWN}, ${DOMAIN_IDP_OWN}:<id> or ${DOMAIN_IDP_SUPERDOMAIN}, got '${idp}'"; exit 1 ;;
    esac
    case $'\n'"${DOMAIN_IDP_SPECS}" in
        *$'\n'"${name}="*)
            err "--domain-idp names '${name}' twice (give each domain one choice)"; exit 1 ;;
    esac
    DOMAIN_IDP_SPECS="${DOMAIN_IDP_SPECS}${DOMAIN_IDP_SPECS:+$'\n'}${name}=${idp}"
}

# domain_idp_check CLUSTER_DOMAIN DOMAINS — cross-checks, run once both are final.
#   * the mesh's OWN domain (CLUSTER_DOMAIN) always uses the superdomain Casdoor, as
#     in the Studio (local_mesh_bootstrap rejects it, local_mesh_domains forces it);
#   * when the builder was given a --domains list (x86 client images), every
#     --domain-idp name must be one of its elements. Builders with no such list
#     (the nine ARM/Jetson builders, and any x86 NODE role) have nothing to check
#     the name against and accept any valid DNS name.
domain_idp_check() {
    local own listed rec name idp d found
    own="${1:-}"
    listed="${2:-}"
    [ -n "${DOMAIN_IDP_SPECS}" ] || return 0
    while IFS= read -r rec; do
        [ -n "${rec}" ] || continue
        name="${rec%%=*}"
        idp="${rec#*=}"
        if [ "${idp%%:*}" = "${DOMAIN_IDP_OWN}" ] && [ -n "${own}" ] && [ "${name}" = "${own}" ]; then
            err "--domain-idp ${name}=own: '${name}' is this mesh's own domain (--cluster-domain) and always uses the superdomain Casdoor"; exit 1
        fi
        if [ -n "${listed}" ]; then
            found=false
            for d in ${listed//,/ }; do
                if [ "${d}" = "${name}" ]; then found=true; fi
            done
            if ! ${found}; then
                err "--domain-idp names '${name}', which is not in --domains (${listed})"; exit 1
            fi
        fi
    done <<< "${DOMAIN_IDP_SPECS}"
}

# domain_idp_own_names — the own-Casdoor domains, one per line, in the order given.
domain_idp_own_names() {
    local rec
    [ -n "${DOMAIN_IDP_SPECS}" ] || return 0
    while IFS= read -r rec; do
        case "${rec#*=}" in
            "${DOMAIN_IDP_OWN}"|"${DOMAIN_IDP_OWN}:"*) printf '%s\n' "${rec%%=*}" ;;
        esac
    done <<< "${DOMAIN_IDP_SPECS}"
}

# domain_idp_plan_line — the --print-plan line. Prints NOTHING when no domain is
# `own`, so every plan without the flag keeps its bytes.
domain_idp_plan_line() {
    local names
    names="$(domain_idp_own_names | paste -sd, -)"
    if [ -n "${names}" ]; then printf 'PLAN_DOMAIN_IDP=%s\n' "${names}"; fi
    return 0
}

# domain_idp_bake DIR — write DIR/domain-idp (only the own domains), or make sure no
# such file is there. DIR is the sysroot's /etc/hugmesh, which exists by now.
domain_idp_bake() {
    local dir names
    dir="${1:?domain_idp_bake needs the sysroot /etc/hugmesh directory}"
    names="$(domain_idp_own_names)"
    if [ -z "${names}" ]; then
        rm -f "${dir}/domain-idp"
        return 0
    fi
    mkdir -p "${dir}"
    printf '%s\n' "${names}" | sed "s/\$/=${DOMAIN_IDP_OWN}/" > "${dir}/domain-idp"
    chmod 0644 "${dir}/domain-idp"
    if declare -F info >/dev/null 2>&1; then
        info "Baked per-domain IdP choice -> /etc/hugmesh/domain-idp ($(printf '%s' "${names}" | paste -sd, -) = ${DOMAIN_IDP_OWN})"
    fi
    return 0
}

# ── the casdoor-domains ApplicationSet elements (#266) ─────────────────────────────
# admin-bff McsCategoryAllocator (decision 29c): FLOOR 256, CEILING 1023, two per domain.
DOMAIN_IDP_MCS_FLOOR=256
DOMAIN_IDP_MCS_MAX_SLOT=383
# Namespace prefixes the platform's own manifests use: an own domain's <slug>-pki must
# never land in one of them.
DOMAIN_IDP_RESERVED_SLUGS="hugmesh"

# Where the admin-bff pod reads the build's domain rows (the domain-registry-import
# ConfigMap's domains.json, mounted by manifests/admin-bff-api/deployment.yaml).
DOMAIN_IDP_IMPORT_FILE="/etc/hugmesh/domain-registry/domains.json"

# domain_idp_default_slug NAME — the Studio's default_brand_id: lowercase, every run of
# characters outside [a-z0-9] becomes one '-', leading and trailing '-' dropped.
domain_idp_default_slug() {
    printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

# domain_idp_elements — one "<slug> <domain>" line per own domain, in the order given.
domain_idp_elements() {
    local rec name idp slug
    [ -n "${DOMAIN_IDP_SPECS}" ] || return 0
    while IFS= read -r rec; do
        [ -n "${rec}" ] || continue
        name="${rec%%=*}"
        idp="${rec#*=}"
        case "${idp}" in
            "${DOMAIN_IDP_OWN}:"*) slug="${idp#*:}" ;;
            "${DOMAIN_IDP_OWN}") slug="$(domain_idp_default_slug "${name}")" ;;
            *) continue ;;
        esac
        printf '%s %s\n' "${slug}" "${name}"
    done <<< "${DOMAIN_IDP_SPECS}"
}

# domain_idp_render_appset TREE [BRAND] — write the own domains into
# TREE/apps/05b-casdoor-domains.yaml, and the same rows (with the same SELinux pairs)
# into TREE/apps/31-admin-bff-api.yaml for the admin-bff's first-start import. TREE is
# the BAKED cluster tree, after rebrand_sysroot, which renames the platform's hugmesh-*
# namespaces to BRAND-*, so BRAND is reserved beside hugmesh. No own domain: nothing is touched, so the image is
# byte-identical to one built without the flag. Any refusal writes nothing and exits 1.
domain_idp_render_appset() {
    local tree brand appset admin n slug name seen r lines tmp json
    tree="${1:?domain_idp_render_appset needs the baked cluster tree}"
    brand="${2:-}"
    appset="${tree}/apps/05b-casdoor-domains.yaml"
    admin="${tree}/apps/31-admin-bff-api.yaml"
    lines="$(domain_idp_elements)"
    [ -n "${lines}" ] || return 0
    # A client image bakes no cluster tree: /etc/hugmesh/domain-idp is its whole record.
    [ -d "${tree}" ] || return 0
    if [ ! -f "${appset}" ]; then
        err "--domain-idp: own domains were given but the baked tree has no apps/05b-casdoor-domains.yaml"; exit 1
    fi
    if [ "$(grep -cE '^[[:space:]]+elements: \[\]$' "${appset}")" != 1 ]; then
        err "--domain-idp: apps/05b-casdoor-domains.yaml no longer carries exactly one 'elements: []' line to fill; refusing to guess where the elements go"; exit 1
    fi
    n=0
    seen=" "
    while read -r slug name; do
        if [ -z "${slug}" ] || ! [[ "${slug}" =~ ^[a-z0-9]([a-z0-9-]{0,57}[a-z0-9])?$ ]]; then
            err "--domain-idp ${name}: its id '${slug}' is not a DNS label of at most 59 characters (it names the ${slug}-pki namespace); give one with ${name}=own:<id>"; exit 1
        fi
        for r in ${DOMAIN_IDP_RESERVED_SLUGS} ${brand}; do
            if [ "${slug}" = "${r}" ]; then
                err "--domain-idp ${name}: id '${slug}' would put its Casdoor in the platform's own ${r}-pki namespace; give another with ${name}=own:<id>"; exit 1
            fi
        done
        case "${seen}" in
            *" ${slug} "*) err "--domain-idp: two own domains share the id '${slug}' (one namespace, one Vault path); give one of them another with <domain>=own:<id>"; exit 1 ;;
        esac
        seen="${seen}${slug} "
        n=$((n + 1))
    done <<< "${lines}"
    if [ "${n}" -gt $((DOMAIN_IDP_MCS_MAX_SLOT + 1)) ]; then
        err "--domain-idp: ${n} own domains, but the SELinux category range holds $((DOMAIN_IDP_MCS_MAX_SLOT + 1))"; exit 1
    fi
    if [ ! -f "${admin}" ]; then
        err "--domain-idp: own domains were given but the baked tree has no apps/31-admin-bff-api.yaml to hand them to the admin-bff"; exit 1
    fi
    if [ "$(grep -cE '^      patches:$' "${admin}")" != 1 ]; then
        err "--domain-idp: apps/31-admin-bff-api.yaml no longer carries exactly one '      patches:' line; refusing to guess where the domain import goes"; exit 1
    fi
    tmp="$(mktemp)"
    n=0
    {
        echo "        elements:"
        echo "          # Written by the builder from --domain-idp (#266); the git copy stays empty."
        while read -r slug name; do
            printf '          - { slug: "%s", clusterDomain: "%s", casdoorOrg: "%s", nsPrefix: "%s", selinuxLevel: "s0:c%d", selinuxLevelPg: "s0:c%d", idp: "own" }\n' \
                "${slug}" "${name}" "${slug}" "${slug}" \
                $((DOMAIN_IDP_MCS_FLOOR + 2 * n)) $((DOMAIN_IDP_MCS_FLOOR + 2 * n + 1))
            n=$((n + 1))
        done <<< "${lines}"
    } > "${tmp}"
    awk -v f="${tmp}" '
        /^[[:space:]]+elements: \[\]$/ { while ((getline l < f) > 0) print l; next }
        { print }' "${appset}" > "${appset}.new" && mv "${appset}.new" "${appset}"
    # The same rows, for the admin-bff's first-start import (#266): its allocator then
    # treats these MCS pairs as taken. JSON has no single quote, and every value here is
    # a DNS name, a DNS label or s0:cN, so a single-quoted YAML scalar holds it verbatim.
    json="["
    n=0
    while read -r slug name; do
        [ "${n}" = 0 ] || json="${json},"
        json="${json}$(printf '{"clusterDomain":"%s","nsPrefix":"%s","casdoorOrg":"%s","idp":"own","selinuxLevel":"s0:c%d","selinuxLevelPg":"s0:c%d"}' \
            "${name}" "${slug}" "${slug}" \
            $((DOMAIN_IDP_MCS_FLOOR + 2 * n)) $((DOMAIN_IDP_MCS_FLOOR + 2 * n + 1)))"
        n=$((n + 1))
    done <<< "${lines}"
    json="${json}]"
    {
        echo "        # Written by the builder from --domain-idp (#266): the own-Casdoor domains, for"
        echo "        # the admin-bff's first-start import (manifests/admin-bff-api/domain-registry-import.yaml)."
        echo "        - target: { version: v1, kind: ConfigMap, name: admin-bff-domain-registry-import }"
        echo "          patch: |-"
        echo "            - { op: replace, path: /data/import-path, value: \"${DOMAIN_IDP_IMPORT_FILE}\" }"
        printf "            - { op: replace, path: /data/domains.json, value: '%s' }\n" "${json}"
    } > "${tmp}"
    awk -v f="${tmp}" '
        { print }
        /^      patches:$/ { while ((getline l < f) > 0) print l }' "${admin}" > "${admin}.new" && mv "${admin}.new" "${admin}"
    rm -f "${tmp}"
    if declare -F info >/dev/null 2>&1; then
        info "Rendered ${n} own-Casdoor domain(s) into apps/05b-casdoor-domains.yaml ($(printf '%s\n' "${lines}" | awk '{print $2}' | paste -sd, -))"
    fi
    return 0
}
