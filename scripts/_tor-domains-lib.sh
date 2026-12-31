#!/usr/bin/env bash
# _tor-domains-lib.sh — SOURCED helper: bake a node's list of per-domain Tor front doors
# (hugmesh-generator#582, the node-image half; decision 68 = A).
#
#   --tor-domain SLUG   (repeatable) one domain's onion key directory name
#   --tor-device SLUG   (once) give THIS device an onion of its own, registered to the
#                       domain SLUG (hugmesh-generator#1642 part c; `default` for the
#                       mesh's own brand)
#
# SLUG is the key directory name the Studio gives a domain whose "Tor front door" is
# ticked (core/domain_services.onion_slug: `shop.example` -> `shop-example`, or the
# brand id the record stores). The node agent's contract is one slug per line of
# /etc/hugmesh/tor/domains, each `[a-z0-9][a-z0-9-]{0,62}`
# (specs/usr/sbin/hugmesh-tor-reconcile); hugmesh-tor-reconcile then gives each listed
# slug its own HiddenService and exports `/var/lib/hugmesh/tor/<slug>.hostname` once
# tor has minted it on first boot. The key itself is minted on the node and never baked.
#
# ONE implementation, sourced by the five stage4 builders that bake the Tor node agent
# (x86, rpi5, jetson, orangepi5, orangepi4-lts).
#
# Checked here, at second 0: the slug pattern (the reconcile would silently skip
# anything else, so it is refused before hours of build), and one slug per name.
# A slug given to an image that does not run Tor on a node role (tor not selected, or a
# client role) is dropped with a warning: the file would do nothing there.
#
# THE HAND-OFF. The baked file is only the starting list. At runtime
# hugmesh-tor-export-sync replaces it from admin-bff's signed export once that export
# manages the list (domainsManaged=true); until then the baked list stays in force.
#
# CONTRACT FOR CALLERS (all of it lives in the builder):
#   * define err() — this file calls it and then `exit 1`; info()/warn() are used when
#     defined;
#   * call tor_domain_add "${2:-}" from the argument loop;
#   * print tor_domains_plan_line inside the --print-plan block, after TOR_ONION,
#     passing `on` when _tor_node_selected and `off` otherwise;
#   * call tor_domains_render "${SYSROOT}" on|off after the tor runlevel block.
#
# THE DEVICE'S OWN ONION. --tor-device writes SYSROOT/etc/hugmesh/tor/device (one line,
# the domain slug). hugmesh-tor-reconcile then gives the device one more onion, whose
# key is minted on the device at first boot and never leaves it (no copy is baked,
# kept by the Studio or sent to a server), so each device built from the same settings
# gets its own address. Same slug rule, same drop-with-a-warning when tor does not run
# on a node role.
#
# With no flag nothing is touched, so the image is byte-identical to one built without
# it. Nothing here runs err/exit inside a subshell, and nothing uses `local a=$1 b=$a`.

# The slugs in the order given, space-separated (a slug holds no space).
TOR_DOMAIN_SLUGS=""
# The domain this device's own onion is registered to (--tor-device), or "".
TOR_DEVICE_DOMAIN=""

# tor_domain_add VALUE — parse and check one --tor-domain argument.
tor_domain_add() {
    local slug
    slug="${1:-}"
    if [ -z "${slug}" ]; then
        err "--tor-domain needs a value: the domain's onion key directory name, e.g. shop-example"; exit 1
    fi
    if ! [[ "${slug}" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
        err "--tor-domain '${slug}' is not a key directory name (allowed: lowercase letters, digits and '-', starting with a letter or digit, at most 63 characters; a domain's dots become dashes)"; exit 1
    fi
    case " ${TOR_DOMAIN_SLUGS} " in
        *" ${slug} "*)
            err "--tor-domain names '${slug}' twice (one onion per domain)"; exit 1 ;;
    esac
    TOR_DOMAIN_SLUGS="${TOR_DOMAIN_SLUGS}${TOR_DOMAIN_SLUGS:+ }${slug}"
}

# tor_device_set VALUE — parse and check the one --tor-device argument.
tor_device_set() {
    local slug
    slug="${1:-}"
    if [ -z "${slug}" ]; then
        err "--tor-device needs a value: the domain this device's own onion is registered to (its onion key directory name, e.g. shop-example, or default)"; exit 1
    fi
    if ! [[ "${slug}" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
        err "--tor-device '${slug}' is not a domain key directory name (allowed: lowercase letters, digits and '-', starting with a letter or digit, at most 63 characters; a domain's dots become dashes)"; exit 1
    fi
    if [ -n "${TOR_DEVICE_DOMAIN}" ]; then
        err "--tor-device is given twice ('${TOR_DEVICE_DOMAIN}' and '${slug}'): a device has one onion of its own"; exit 1
    fi
    TOR_DEVICE_DOMAIN="${slug}"
}

# tor_domains_plan_line on|off — the --print-plan lines; NOTHING without the flags.
tor_domains_plan_line() {
    if [ -n "${TOR_DOMAIN_SLUGS}" ]; then
        if [ "${1:-off}" = on ]; then
            printf 'PLAN_TOR_DOMAINS=%s\n' "${TOR_DOMAIN_SLUGS// /,}"
        else
            printf 'PLAN_TOR_DOMAINS=dropped (tor is not selected on a node role): %s\n' "${TOR_DOMAIN_SLUGS// /,}"
        fi
    fi
    if [ -n "${TOR_DEVICE_DOMAIN}" ]; then
        if [ "${1:-off}" = on ]; then
            printf 'PLAN_TOR_DEVICE=%s\n' "${TOR_DEVICE_DOMAIN}"
        else
            printf 'PLAN_TOR_DEVICE=dropped (tor is not selected on a node role): %s\n' "${TOR_DEVICE_DOMAIN}"
        fi
    fi
    return 0
}

# tor_domains_render SYSROOT on|off — write SYSROOT/etc/hugmesh/tor/domains (one slug
# per line, 0644) when tor runs on this node role; warn and write nothing otherwise.
tor_domains_render() {
    local root sel dir s
    root="${1:?tor_domains_render needs the sysroot}"
    sel="${2:-off}"
    tor_device_render "${root}" "${sel}"
    [ -n "${TOR_DOMAIN_SLUGS}" ] || return 0
    if [ "${sel}" != on ]; then
        if declare -F warn >/dev/null 2>&1; then
            warn "--tor-domain ${TOR_DOMAIN_SLUGS// /,}: tor is not selected on a node role, so no onion is minted for these domains; nothing written"
        else
            printf 'WARNING: --tor-domain %s: tor is not selected on a node role; nothing written\n' "${TOR_DOMAIN_SLUGS// /,}" >&2
        fi
        return 0
    fi
    dir="${root}/etc/hugmesh/tor"
    mkdir -p "${dir}"
    {
        echo "# Baked by the image builder from --tor-domain (hugmesh-generator#582): one Tor"
        echo "# domain's onion key directory name per line. hugmesh-tor-reconcile gives each its"
        echo "# own onion; hugmesh-tor-export-sync replaces this list once admin-bff manages it."
        for s in ${TOR_DOMAIN_SLUGS}; do printf '%s\n' "${s}"; done
    } > "${dir}/domains.new"
    chmod 0644 "${dir}/domains.new"
    mv "${dir}/domains.new" "${dir}/domains"
    if declare -F info >/dev/null 2>&1; then
        info "Tor: baked $(printf '%s\n' ${TOR_DOMAIN_SLUGS} | wc -l | tr -d ' ') per-domain front door(s) into /etc/hugmesh/tor/domains (${TOR_DOMAIN_SLUGS// /,}); each onion is minted on the node at first boot"
    fi
    return 0
}

# tor_device_render SYSROOT on|off — write SYSROOT/etc/hugmesh/tor/device (the one
# domain slug, 0644) when tor runs on this node role; warn and write nothing otherwise.
# Called by tor_domains_render, so the builders need no second call.
tor_device_render() {
    local root sel dir
    root="${1:?tor_device_render needs the sysroot}"
    sel="${2:-off}"
    [ -n "${TOR_DEVICE_DOMAIN}" ] || return 0
    if [ "${sel}" != on ]; then
        if declare -F warn >/dev/null 2>&1; then
            warn "--tor-device ${TOR_DEVICE_DOMAIN}: tor is not selected on a node role, so this device gets no onion of its own; nothing written"
        else
            printf 'WARNING: --tor-device %s: tor is not selected on a node role; nothing written\n' "${TOR_DEVICE_DOMAIN}" >&2
        fi
        return 0
    fi
    dir="${root}/etc/hugmesh/tor"
    mkdir -p "${dir}"
    {
        echo "# Baked by the image builder from --tor-device (hugmesh-generator#1642 part c): the"
        echo "# domain this device's own onion is registered to. hugmesh-tor-reconcile mints the"
        echo "# onion's key on this device at first boot; it never leaves the device."
        printf '%s\n' "${TOR_DEVICE_DOMAIN}"
    } > "${dir}/device.new"
    chmod 0644 "${dir}/device.new"
    mv "${dir}/device.new" "${dir}/device"
    if declare -F info >/dev/null 2>&1; then
        info "Tor: baked this device's own onion, registered to domain '${TOR_DEVICE_DOMAIN}', into /etc/hugmesh/tor/device; its key is minted on the device at first boot"
    fi
    return 0
}
