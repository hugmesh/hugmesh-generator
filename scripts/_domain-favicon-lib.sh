#!/usr/bin/env bash
# _domain-favicon-lib.sh — SOURCED helper: each domain's browser tab icon, from the
# Studio to a new mesh (hugmesh-generator#1587; operator choice 2026-12-26: "every
# domain, once"). ONE implementation, sourced by the four stage4 builders that bake a
# cluster tree (x86, rpi5, orangepi5, orangepi4-lts).
#
#   --domain-favicon <domain>=data:image/<png|x-icon|gif|webp>;base64,<data>   (repeatable)
#
# The value is exactly the Studio's stored shape (core/favicon.py: Domain.favicon and
# cluster_favicon), so the Studio passes it through unchanged and no file has to reach
# the build container.
#
# THE HAND-OFF. domain_favicon_render writes ONE JSON-6902 patch into the BAKED
# apps/31-admin-bff-api.yaml (which ArgoCD reads from the image) that fills the
# git-empty admin-bff-domain-favicon-seed ConfigMap: one binaryData key per domain,
# named after it. The admin-bff mounts it as one file per domain
# (manifests/admin-bff-api/deployment.yaml) and its DomainFaviconSeed puts each icon on
# its domain ONCE: the first time that domain is registered and its icon was never set
# or removed, at first start or when a SUPERADMIN adds the domain later. So the mesh's
# own domain and domains the build does not import get theirs too.
#
# Checked here, at second 0: a lowercase DNS name, one icon per name, the data: URI
# shape, valid base64, at most 64 KiB once decoded (the admin service's limit), and the
# file's first bytes being the type the URI names. The admin service re-checks every
# file by its full upload rules (square, 16..512 px, not damaged) and skips one it
# refuses; the Studio applies the same rules before it ever emits the flag.
# Refused at bake, before anything is written: icons whose encoded size adds up past
# what one ConfigMap can hold, and a baked 31 that is missing or no longer carries
# exactly one `      patches:` line.
#
# CONTRACT FOR CALLERS (all of it lives in the builder):
#   * define err() — this file calls it and then `exit 1`;
#   * call domain_favicon_add "${2:-}" from the argument loop;
#   * print domain_favicon_plan_line inside the --print-plan block;
#   * call domain_favicon_render "${SYSROOT}/var/lib/hugmesh/cluster" after
#     rebrand_sysroot (nothing may rewrite the encoded bytes afterwards).
#
# With no flag nothing is touched, so the image is byte-identical to one built without
# it. Nothing here runs err/exit inside a subshell, and nothing uses `local a=$1 b=$a`.

DOMAIN_FAVICON_MAX_BYTES=65536
# A ConfigMap (and the Application that carries this patch) must stay under 1 MiB. The
# encoded icons may take 900000 bytes of it: about ten icons at the 64 KiB maximum, far
# more at a typical size of a few KiB.
DOMAIN_FAVICON_MAX_TOTAL_B64=900000

# Newline-separated "<domain>=<data URI>" records, in the order given.
DOMAIN_FAVICON_SPECS=""

# _domain_favicon_kind FILE — print png|x-icon|gif|webp from the first bytes, or nothing.
_domain_favicon_kind() {
    local head
    head="$(od -An -tx1 -N12 "${1}" 2>/dev/null | tr -d ' \n')"
    case "${head}" in
        89504e470d0a1a0a*) printf 'png' ;;
        00000100*) printf 'x-icon' ;;
        474946383761*|474946383961*) printf 'gif' ;;
        52494646????????57454250) printf 'webp' ;;
    esac
    return 0
}

# domain_favicon_add VALUE — parse and check one --domain-favicon argument.
domain_favicon_add() {
    local spec name uri mime b64 tmp size kind
    spec="${1:-}"
    if [ -z "${spec}" ]; then
        err "--domain-favicon needs a value: <domain>=data:image/png;base64,..."; exit 1
    fi
    case "${spec}" in
        *=*) ;;
        *) err "--domain-favicon has no '=': expected <domain>=data:image/png;base64,..."; exit 1 ;;
    esac
    name="${spec%%=*}"
    uri="${spec#*=}"
    if [ "${#name}" -gt 253 ] || ! [[ "${name}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
        err "--domain-favicon domain '${name}' is not a valid DNS name (allowed: lowercase RFC-1123 dotted name)"; exit 1
    fi
    if ! [[ "${uri}" =~ ^data:image/(png|x-icon|gif|webp)\;base64,([A-Za-z0-9+/]+={0,2})$ ]]; then
        err "--domain-favicon ${name}: the icon must be a data:image/png|x-icon|gif|webp;base64,... URI"; exit 1
    fi
    mime="${BASH_REMATCH[1]}"
    b64="${BASH_REMATCH[2]}"
    case $'\n'"${DOMAIN_FAVICON_SPECS}" in
        *$'\n'"${name}="*)
            err "--domain-favicon names '${name}' twice (give each domain one icon)"; exit 1 ;;
    esac
    if [ $(( ${#b64} % 4 )) -ne 0 ]; then
        err "--domain-favicon ${name}: the icon is not valid base64"; exit 1
    fi
    tmp="$(mktemp)"
    if ! printf '%s' "${b64}" | base64 -d > "${tmp}" 2>/dev/null; then
        rm -f "${tmp}"
        err "--domain-favicon ${name}: the icon is not valid base64"; exit 1
    fi
    size="$(wc -c < "${tmp}" | tr -d ' ')"
    kind="$(_domain_favicon_kind "${tmp}")"
    rm -f "${tmp}"
    if [ "${size}" -eq 0 ] || [ "${size}" -gt "${DOMAIN_FAVICON_MAX_BYTES}" ]; then
        err "--domain-favicon ${name}: the icon is ${size} bytes; it must be 1 to ${DOMAIN_FAVICON_MAX_BYTES} bytes (64 KiB)"; exit 1
    fi
    if [ "${kind}" != "${mime}" ]; then
        err "--domain-favicon ${name}: the URI says image/${mime}, but the bytes are ${kind:-not a PNG, ICO, GIF or WebP}"; exit 1
    fi
    DOMAIN_FAVICON_SPECS="${DOMAIN_FAVICON_SPECS}${DOMAIN_FAVICON_SPECS:+$'\n'}${name}=${uri}"
}

# domain_favicon_names — the domains given an icon, one per line, in the order given.
domain_favicon_names() {
    local rec
    [ -n "${DOMAIN_FAVICON_SPECS}" ] || return 0
    while IFS= read -r rec; do
        [ -n "${rec}" ] && printf '%s\n' "${rec%%=*}"
    done <<< "${DOMAIN_FAVICON_SPECS}"
    return 0
}

# domain_favicon_plan_line — the --print-plan line; NOTHING without the flag.
domain_favicon_plan_line() {
    local names
    names="$(domain_favicon_names | paste -sd, -)"
    if [ -n "${names}" ]; then printf 'PLAN_DOMAIN_FAVICON=%s\n' "${names}"; fi
    return 0
}

# domain_favicon_render TREE — the seed patch into TREE/apps/31-admin-bff-api.yaml.
# TREE is the BAKED cluster tree. No icon: nothing is touched. A client image bakes no
# tree, so nothing is done there either. Any refusal writes nothing and exits 1.
domain_favicon_render() {
    local tree admin rec name b64 total tmp n
    tree="${1:?domain_favicon_render needs the baked cluster tree}"
    admin="${tree}/apps/31-admin-bff-api.yaml"
    [ -n "${DOMAIN_FAVICON_SPECS}" ] || return 0
    [ -d "${tree}" ] || return 0
    if [ ! -f "${admin}" ]; then
        err "--domain-favicon: icons were given but the baked tree has no apps/31-admin-bff-api.yaml to hand them to the admin-bff"; exit 1
    fi
    if [ "$(grep -cE '^      patches:$' "${admin}")" != 1 ]; then
        err "--domain-favicon: apps/31-admin-bff-api.yaml no longer carries exactly one '      patches:' line; refusing to guess where the icon seed goes"; exit 1
    fi
    tmp="$(mktemp)"
    total=0
    n=0
    {
        echo "        # Written by the builder from --domain-favicon (#1587): each domain's tab icon,"
        echo "        # put on the domain once by the admin-bff (manifests/admin-bff-api/domain-favicon-seed.yaml)."
        echo "        - target: { version: v1, kind: ConfigMap, name: admin-bff-domain-favicon-seed }"
        echo "          patch: |-"
        echo "            - { op: add, path: /binaryData, value: {} }"
        while IFS= read -r rec; do
            [ -n "${rec}" ] || continue
            name="${rec%%=*}"
            b64="${rec#*;base64,}"
            total=$((total + ${#b64}))
            n=$((n + 1))
            # A domain name holds no '~' or '/', so it is its own JSON pointer token; the
            # base64 alphabet holds nothing a double-quoted YAML scalar would read.
            printf '            - { op: add, path: /binaryData/%s, value: "%s" }\n' "${name}" "${b64}"
        done <<< "${DOMAIN_FAVICON_SPECS}"
    } > "${tmp}"
    if [ "${total}" -gt "${DOMAIN_FAVICON_MAX_TOTAL_B64}" ]; then
        rm -f "${tmp}"
        err "--domain-favicon: the ${n} icons take ${total} bytes encoded, more than the ${DOMAIN_FAVICON_MAX_TOTAL_B64} one ConfigMap can carry; use smaller icons (most are a few KiB)"; exit 1
    fi
    awk -v f="${tmp}" '
        { print }
        /^      patches:$/ { while ((getline l < f) > 0) print l }' "${admin}" > "${admin}.new" && mv "${admin}.new" "${admin}"
    rm -f "${tmp}"
    if declare -F info >/dev/null 2>&1; then
        info "Rendered ${n} domain tab icon(s) into the admin-bff's icon seed ($(domain_favicon_names | paste -sd, -))"
    fi
    return 0
}
