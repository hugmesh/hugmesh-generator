#!/usr/bin/env bash
# _page-editors-lib.sh — SOURCED helper: the page editors' GitHub repositories, from the
# Studio to a new mesh (hugmesh-generator#1609, phase 1: "setup seeds the editors"). ONE
# implementation, sourced by the four stage4 builders that bake a cluster tree (x86, rpi5,
# orangepi5, orangepi4-lts).
#
#   --page-editors <org>/<pages-repo>[,<org>/<settings-repo>]
#
# The admin console's two web editors (public pages, app settings) open a pull request on
# GitHub when an admin saves. With no setting they ship dark ("Editing from the web is not set
# up on this deployment"). The Studio's page editors setting (core/page_editors.py) becomes
# this one flag. `{domain}` in the pages repository stands for each domain, dots as dashes.
#
# THE HAND-OFF. page_editors_render writes ONE JSON-6902 patch into the BAKED
# apps/31-admin-bff-api.yaml (which ArgoCD reads from the image) that fills the git-empty
# admin-bff-contentedit-seed ConfigMap with three keys named after the admin service's own
# settings (app.contentedit.mode, .pages.repo, .attributes.repo). The Deployment mounts that
# ConfigMap as a Spring config tree (SPRING_CONFIG_IMPORT), so the service reads them as
# settings. An operator's own admin-bff-contentedit ConfigMap (the hand-made way, still
# supported) is read as environment variables, which win over the seed.
#
# NO TOKEN rides this flag, the image or the patch. The operator puts the fine-grained token in
# the cluster's admin-bff-contentedit-token secret (key `token`). Until then the editors are on
# and say that no token is set, and the admin service's token check says the same.
#
# Checked here, at second 0: one or two `owner/name` values, a GitHub owner (letters, digits,
# single hyphens, at most 39), a repository name (letters, digits, '.', '-', '_', at most 100,
# `{domain}` allowed), not given twice. Refused at render: a baked 31 that is missing or no
# longer carries exactly one `      patches:` line.
#
# CONTRACT FOR CALLERS (all of it lives in the builder):
#   * define err() — this file calls it and then `exit 1`;
#   * call page_editors_add "${2:-}" from the argument loop;
#   * print page_editors_plan_line inside the --print-plan block;
#   * call page_editors_render "${SYSROOT}/var/lib/hugmesh/cluster" after rebrand_sysroot
#     (rebrand rewrites "hugmesh/" and "hugmesh-", which a repository name may contain).
#
# With no flag nothing is touched, so the image is byte-identical to one built without it.
# Nothing here runs err/exit inside a subshell, and nothing uses `local a=$1 b=$a`.

PAGE_EDITORS_PAGES=""
PAGE_EDITORS_SETTINGS=""

# _page_editors_repo_ok OWNER/NAME — 0 when it is a GitHub owner/name ({domain} allowed).
_page_editors_repo_ok() {
    local v owner name probe
    v="${1:-}"
    case "${v}" in */*) ;; *) return 1 ;; esac
    owner="${v%%/*}"
    name="${v#*/}"
    [[ "${owner}" =~ ^[A-Za-z0-9]([A-Za-z0-9]|-[A-Za-z0-9]){0,38}$ ]] || return 1
    [ "${#owner}" -le 39 ] || return 1
    probe="${name//\{domain\}/x}"
    [[ "${probe}" =~ ^[A-Za-z0-9._-]{1,100}$ ]] || return 1
    case "${probe}" in .|..) return 1 ;; esac
    return 0
}

# page_editors_add VALUE — parse and check the one --page-editors argument.
page_editors_add() {
    local spec pages settings
    spec="${1:-}"
    if [ -z "${spec}" ]; then
        err "--page-editors needs a value: <org>/<pages-repo>[,<org>/<settings-repo>]"; exit 1
    fi
    if [ -n "${PAGE_EDITORS_PAGES}" ]; then
        err "--page-editors is given twice (one value names both repositories)"; exit 1
    fi
    pages="${spec%%,*}"
    settings=""
    case "${spec}" in *,*) settings="${spec#*,}" ;; esac
    case "${settings}" in *,*)
        err "--page-editors takes at most two repositories: <org>/<pages-repo>[,<org>/<settings-repo>]"; exit 1 ;;
    esac
    if ! _page_editors_repo_ok "${pages}"; then
        err "--page-editors: '${pages}' is not a GitHub <owner>/<repository> (letters, digits, '.', '-' and '_'; {domain} stands for the domain)"; exit 1
    fi
    case "${spec}" in *,)
        err "--page-editors: the settings repository after ',' is empty"; exit 1 ;;
    esac
    if [ -n "${settings}" ] && ! _page_editors_repo_ok "${settings}"; then
        err "--page-editors: '${settings}' is not a GitHub <owner>/<repository> (letters, digits, '.', '-' and '_')"; exit 1
    fi
    PAGE_EDITORS_PAGES="${pages}"
    PAGE_EDITORS_SETTINGS="${settings}"
}

# page_editors_plan_line — the --print-plan line; NOTHING without the flag.
page_editors_plan_line() {
    if [ -n "${PAGE_EDITORS_PAGES}" ]; then
        printf 'PLAN_PAGE_EDITORS=%s%s\n' "${PAGE_EDITORS_PAGES}" "${PAGE_EDITORS_SETTINGS:+,${PAGE_EDITORS_SETTINGS}}"
    fi
    return 0
}

# page_editors_render TREE — the seed patch into TREE/apps/31-admin-bff-api.yaml. TREE is the
# BAKED cluster tree. No flag: nothing is touched. A client image bakes no tree, so nothing is
# done there either. Any refusal writes nothing and exits 1.
page_editors_render() {
    local tree admin tmp value
    tree="${1:?page_editors_render needs the baked cluster tree}"
    admin="${tree}/apps/31-admin-bff-api.yaml"
    [ -n "${PAGE_EDITORS_PAGES}" ] || return 0
    [ -d "${tree}" ] || return 0
    if [ ! -f "${admin}" ]; then
        err "--page-editors: the baked tree has no apps/31-admin-bff-api.yaml to hand the repositories to the admin-bff"; exit 1
    fi
    if [ "$(grep -cE '^      patches:$' "${admin}")" != 1 ]; then
        err "--page-editors: apps/31-admin-bff-api.yaml no longer carries exactly one '      patches:' line; refusing to guess where the editor seed goes"; exit 1
    fi
    # Every value is an owner/name checked above (no quote, backslash or '#'), so a
    # double-quoted flow scalar holds it verbatim.
    value="{ \"app.contentedit.mode\": \"pull-request\", \"app.contentedit.pages.repo\": \"${PAGE_EDITORS_PAGES}\""
    if [ -n "${PAGE_EDITORS_SETTINGS}" ]; then
        value="${value}, \"app.contentedit.attributes.repo\": \"${PAGE_EDITORS_SETTINGS}\""
    fi
    value="${value} }"
    tmp="$(mktemp)"
    {
        echo "        # Written by the builder from --page-editors (#1609): the page editors' GitHub"
        echo "        # repositories, read by the admin-bff as settings (manifests/admin-bff-api/contentedit-seed.yaml)."
        echo "        - target: { version: v1, kind: ConfigMap, name: admin-bff-contentedit-seed }"
        echo "          patch: |-"
        echo "            - { op: add, path: /data, value: ${value} }"
    } > "${tmp}"
    awk -v f="${tmp}" '
        { print }
        /^      patches:$/ { while ((getline l < f) > 0) print l }' "${admin}" > "${admin}.new" && mv "${admin}.new" "${admin}"
    rm -f "${tmp}"
    if declare -F info >/dev/null 2>&1; then
        info "Rendered the page editors' repositories into the admin-bff's editor seed (${PAGE_EDITORS_PAGES}${PAGE_EDITORS_SETTINGS:+, ${PAGE_EDITORS_SETTINGS}})"
    fi
    return 0
}
